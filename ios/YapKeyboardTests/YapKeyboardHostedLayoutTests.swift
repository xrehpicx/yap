import SwiftUI
import UIKit
import XCTest
import YapCore

/// Yap Keyboard's real controller, laid out the way the keyboard's host lays it out.
///
/// What the host does was read off the running extension on iOS 27.3: it puts the
/// controller's input view in a plain view, gives it that view's bounds as its frame and
/// a width-and-height autoresizing mask, and adds no constraint of its own. The keyboard
/// asks for its height with one constraint just under required, and the host sizes itself
/// to that.
///
/// A text view that returns the controller as its `inputViewController` does not do the
/// same. That host pins the input view with constraints, so a root with no width of its
/// own is still given one, which is how Build 9's keyboard looked right in an app and was
/// zero wide in the extension. `KeyboardHost` below stands in for the real one.
///
/// These run on a simulator: `run-on-simulator.sh`, next to this file, compiles them
/// with the keyboard's sources and runs them. They cannot be in the YapCore package's
/// tests, which run on the Mac and have no UIKit.
///
/// Every keyboard here is made on a store of the test's own. A process started on a
/// simulator is handed the simulator's real App Group when it asks for one, entitled or
/// not, so Yap's shared store in this process is the one the Yap installed there keeps
/// its settings in. Nothing in this file names it, and the script checks that those
/// settings are what they were once the tests have run.
///
/// What still leaves the process is the Darwin notification a save posts. It is how the
/// keyboard hears of a change, and the same for every process on the simulator: a Yap
/// that is running reads its own settings again and finds them as they were.
@MainActor
final class YapKeyboardHostedLayoutTests: XCTestCase {
    /// The widths the keyboard is given on an iPhone 16 Pro and an iPhone 18 Pro.
    private static let widths: [CGFloat] = [390, 393, 402]

    /// The keyboard's store for one test: a folder and defaults nothing else uses.
    private var store: YapSharedStore!
    private var storeFolder: URL!
    private var defaultsSuite: String!

    override func setUp() async throws {
        try await super.setUp()
        let id = UUID().uuidString
        // The script names a folder that goes when the run ends, however it ends.
        let parent = ProcessInfo.processInfo.environment["YAP_KEYBOARD_TESTS_STORES"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let folder = parent.appendingPathComponent("yap-keyboard-hosted-store-\(id)", isDirectory: true)
        let suite = "com.yap-dictate.ios.keyboard-tests.\(id)"
        storeFolder = folder
        defaultsSuite = suite
        store = YapSharedStore(
            customContainerURL: folder,
            customDefaults: try XCTUnwrap(UserDefaults(suiteName: suite))
        )
        XCTAssertFalse(store.isUsingAppGroupContainer)
        XCTAssertEqual(store.containerURL, folder)
    }

    override func tearDown() async throws {
        store = nil
        if let defaultsSuite {
            UserDefaults.standard.removePersistentDomain(forName: defaultsSuite)
        }
        if let storeFolder {
            try? FileManager.default.removeItem(at: storeFolder)
        }
        try await super.tearDown()
    }

    // MARK: - The Host

    /// The keyboard's host, as far as layout goes: a frame and a mask, and the height the
    /// keyboard asks for.
    @MainActor
    private final class KeyboardHost {
        let controller: KeyboardViewController
        let container = UIView(frame: .zero)
        let root: UIView

        /// - Parameters:
        ///   - store: the store the keyboard is made on.
        ///   - laidOutByConstraintsAlone: Build 9's root, for the control at the end of
        ///     this file.
        init(store: YapSharedStore, laidOutByConstraintsAlone: Bool = false) {
            controller = KeyboardViewController(store: store)
            // `loadView` and `viewDidLoad` run here, with no width to be had yet.
            root = controller.view
            if laidOutByConstraintsAlone {
                root.translatesAutoresizingMaskIntoConstraints = false
            }
            container.addSubview(root)
            root.frame = container.bounds
            root.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.layoutIfNeeded()
        }

        /// The one constraint the keyboard sizes itself with.
        var heightConstraints: [NSLayoutConstraint] {
            root.constraints.filter {
                $0.firstItem === root && $0.firstAttribute == .height && $0.secondItem == nil
                    && $0.relation == .equal && $0.priority == UILayoutPriority(999)
            }
        }

        var askedHeight: CGFloat {
            heightConstraints.first?.constant ?? 0
        }

        /// Gives the keyboard `width` and the height it asks for. Twice: the keyboard
        /// works its height out from the width it finds itself at, so it may ask again.
        func layOut(width: CGFloat) {
            for _ in 0..<2 {
                container.frame = CGRect(x: 0, y: 0, width: width, height: askedHeight)
                container.setNeedsLayout()
                container.layoutIfNeeded()
            }
        }

        var surface: YapKeyboardSurfaceController? {
            controller.children.compactMap { $0 as? YapKeyboardSurfaceController }.first
        }

        /// The SwiftUI bar and voice keyboard.
        var chrome: UIView? {
            surface?.children.first?.view
        }
    }

    /// A keyboard on this test's store, in a host that has not laid it out yet.
    private func makeHost(laidOutByConstraintsAlone: Bool = false) -> KeyboardHost {
        KeyboardHost(store: store, laidOutByConstraintsAlone: laidOutByConstraintsAlone)
    }

    /// Settings → Keyboard, as Yap would save it: into this test's store.
    private func save(_ mode: YapKeyboardDeckMode) {
        var preferences = YapKeyboardPreferences.default
        preferences.defaultDeckMode = mode
        XCTAssertTrue(store.saveKeyboardPreferences(preferences))
    }

    /// Lets the main queue run until `condition` holds, for at most two seconds.
    private func wait(until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(2)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    /// The root, the surface and its three layers are all the host's size.
    private func assertFillsHost(
        _ host: KeyboardHost, width: CGFloat, height: CGFloat,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let size = CGSize(width: width, height: height)
        let bounds = CGRect(origin: .zero, size: size)
        XCTAssertEqual(host.root.frame, bounds, "root", file: file, line: line)
        let surface = try XCTUnwrap(host.surface, file: file, line: line)
        XCTAssertEqual(surface.view.frame, bounds, "surface", file: file, line: line)
        XCTAssertEqual(try XCTUnwrap(host.chrome, file: file, line: line).frame, bounds, "chrome", file: file, line: line)
        XCTAssertEqual(surface.deck.frame, bounds, "deck", file: file, line: line)
        XCTAssertEqual(surface.overlay.frame, bounds, "overlay", file: file, line: line)
    }

    /// The letters are laid out for the deck's whole width and every one has a keycap.
    private func assertShowsEveryKey(
        _ deck: YapKeyDeckSurfaceView, width: CGFloat,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertFalse(deck.isHidden, file: file, line: line)
        let snapshot = deck.snapshot
        XCTAssertFalse(snapshot.isCollapsed, file: file, line: line)
        XCTAssertEqual(snapshot.size, deck.bounds.size, file: file, line: line)
        XCTAssertEqual(snapshot.rows.map(\.count), [10, 9, 9, 4], file: file, line: line)
        for letter in "qwertyuiopasdfghjklzxcvbnm" {
            XCTAssertNotNil(snapshot.key(typing: String(letter)), "\(letter)", file: file, line: line)
        }
        // Edge to edge: the first key is touched from the left side, the last to the right.
        XCTAssertEqual(snapshot.keys.map(\.hitFrame.minX).min(), 0, file: file, line: line)
        XCTAssertEqual(snapshot.keys.map(\.hitFrame.maxX).max() ?? 0, width, accuracy: 0.01, file: file, line: line)
        for key in snapshot.keys {
            XCTAssertTrue(deck.bounds.contains(key.visualFrame), "\(key.id)", file: file, line: line)
        }
        // Drawn, not only measured: a keycap on screen for each of them.
        let caps = (deck.layer.sublayers?.first?.sublayers ?? []).filter {
            !$0.isHidden && $0.frame.width > 1 && deck.bounds.intersects($0.frame)
        }
        XCTAssertGreaterThanOrEqual(caps.count, snapshot.keys.count, file: file, line: line)
        XCTAssertEqual(deck.accessibilityElements?.count, snapshot.keys.count, file: file, line: line)
    }

    // MARK: - The Root

    func testTheRootIsTheOneInputViewAndTakesItsWidthFromTheHost() throws {
        save(.voice)
        let host = makeHost()
        XCTAssertTrue(host.root is YapAudibleInputView)
        XCTAssertTrue(host.controller.inputView === host.root)
        // The host says how wide the keyboard is through the root's frame, and Auto
        // Layout only reads a frame with this on.
        XCTAssertTrue(host.root.translatesAutoresizingMaskIntoConstraints)
        XCTAssertTrue((host.root as? UIInputView)?.allowsSelfSizing == true)
        // One height of the keyboard's own, just under required.
        XCTAssertEqual(host.heightConstraints.count, 1)
        XCTAssertEqual(host.askedHeight, YapKeyboardMetrics.voiceDeckHeight)
    }

    /// The root paints nothing the eye can see behind the keys, catches every touch, and
    /// still clicks.
    ///
    /// It stays a `.keyboard` input view. On an iPhone 16 Pro on iOS 27 the glass sheet
    /// behind Yap's keys and behind the system keyboard's measured the same to the pixel,
    /// so the style lays nothing over the system's glass; what the root must not do is
    /// paint a color of its own there.
    ///
    /// Nor may it be perfectly clear. A keyboard extension is not sent a touch that lands
    /// where it has drawn nothing: with a clear root, in the iOS 27.3 Simulator, a tap in
    /// the 6.7 pt between two keycaps or the 11 pt between two rows typed nothing at all.
    func testTheRootIsClearAndStillPlaysInputClicks() throws {
        for mode in [YapKeyboardDeckMode.voice, .abc] {
            save(mode)
            let host = makeHost()
            host.layOut(width: 402)
            let root = try XCTUnwrap(host.root as? YapAudibleInputView)
            XCTAssertEqual(root.inputViewStyle, .keyboard)
            XCTAssertFalse(root.isOpaque)
            let fill = try XCTUnwrap(root.backgroundColor).cgColor.alpha
            XCTAssertGreaterThan(fill, 0, "a touch between two keys has to be delivered")
            // Under half a step of an 8-bit channel: no pixel is changed by it.
            XCTAssertLessThan(fill * 255, 0.5)
            XCTAssertEqual(root.backgroundColor, YapKeyboardSurfacePalette.touchCatchingClear)
            // What `UIDevice.playInputClick()` asks of the input view before it sounds.
            XCTAssertTrue(root.enableInputClicksWhenVisible)
            XCTAssertTrue((root as UIView) is UIInputViewAudioFeedback)
            XCTAssertTrue(root.allowsSelfSizing)
            // Nor does anything between the root and the keys paint one.
            let surface = try XCTUnwrap(host.surface)
            XCTAssertEqual(surface.view.backgroundColor?.cgColor.alpha ?? 0, 0)
            XCTAssertEqual(surface.deck.backgroundColor?.cgColor.alpha ?? 0, 0)
            XCTAssertFalse(surface.deck.isOpaque)
            XCTAssertEqual(surface.overlay.backgroundColor?.cgColor.alpha ?? 0, 0)
        }
    }

    /// The host puts the keyboard 17 pt under the rim of its glass sheet, or right at it: an
    /// iPhone on iOS 27 showed both, 25 seconds apart in one app. Whichever it is, none
    /// of it is the keyboard's own: it asks for the same height, and its bar starts at the
    /// very top of its view with the keys 50 pt under that.
    func testTheKeyboardAddsNothingOverItsBarWhereverTheHostPutsIt() throws {
        save(.abc)
        let host = makeHost()
        host.layOut(width: 402)
        for gap: CGFloat in [17, 0, 17] {
            let sheet = UIView(frame: CGRect(x: 0, y: 0, width: 402, height: gap + host.askedHeight + 75))
            sheet.addSubview(host.container)
            host.container.frame = CGRect(x: 0, y: gap, width: 402, height: host.askedHeight)
            sheet.setNeedsLayout()
            host.container.setNeedsLayout()
            sheet.layoutIfNeeded()

            XCTAssertEqual(host.askedHeight, 255, "\(gap)")
            try assertFillsHost(host, width: 402, height: 255)
            XCTAssertEqual(host.root.safeAreaInsets, .zero, "\(gap)")
            let chrome = try XCTUnwrap(host.chrome)
            XCTAssertEqual(chrome.convert(CGPoint.zero, to: sheet).y, gap)
            let deck = try XCTUnwrap(host.surface).deck
            let q = try XCTUnwrap(deck.snapshot.key(typing: "q"))
            XCTAssertEqual(deck.convert(q.visualFrame, to: sheet).minY, gap + 50, accuracy: 0.01)
        }
    }

    /// What each input view style brings with it, for the record: printed, not asserted,
    /// since it is the system's to change. Neither paints over a clear root.
    func testWhatEachInputViewStyleAddsOfItsOwn() {
        for (name, style) in [("keyboard", UIInputView.Style.keyboard), ("default", .default)] {
            let view = YapAudibleInputView(frame: CGRect(x: 0, y: 0, width: 402, height: 237), inputViewStyle: style)
            view.backgroundColor = .clear
            view.isOpaque = false
            view.layoutIfNeeded()
            let subviews = view.subviews.map { String(describing: type(of: $0)) }
            let sublayers = (view.layer.sublayers ?? []).map { String(describing: type(of: $0)) }
            print("UIInputView style .\(name): layer \(type(of: view.layer)), subviews \(subviews), sublayers \(sublayers), "
                + "background alpha \(view.backgroundColor?.cgColor.alpha ?? 0), clicks \(view.enableInputClicksWhenVisible)")
            XCTAssertEqual(view.backgroundColor?.cgColor.alpha ?? 0, 0, name)
        }
    }

    // MARK: - Glass

    private func alpha(_ color: UIColor) -> CGFloat {
        var white: CGFloat = 0
        var alpha: CGFloat = 0
        color.getWhite(&white, alpha: &alpha)
        return alpha
    }

    private func white(_ color: UIColor) -> CGFloat {
        var white: CGFloat = 0
        var alpha: CGFloat = 0
        color.getWhite(&white, alpha: &alpha)
        return white
    }

    /// Over the system's glass the keys are filled as the system keyboard's are.
    ///
    /// Measured on an iPhone 16 Pro on iOS 27 in Dark Mode: the glass under the keys is
    /// `RGB(32, 32, 32)` and a system key on it `RGB(68, 68, 68)`. Yap's read 86.
    func testKeysOverTheSystemsGlassAreAsTranslucentAsTheSystems() {
        let dark = YapKeyboardSurfacePalette.resolve(
            appearance: .dark, fallbackIsDark: true, overSystemBackdrop: true,
            accessibility: YapKeyboardAccessibility(), isGlassEra: true
        )
        XCTAssertEqual(alpha(dark.keyFill), 0.16, accuracy: 0.001)
        XCTAssertEqual(white(dark.keyFill), 1, accuracy: 0.001)
        // What that fill reads as over the sheet: the system key's own gray.
        let overSheet = 32 + alpha(dark.keyFill) * (255 - 32)
        XCTAssertEqual(overSheet, 68, accuracy: 0.5)
        XCTAssertEqual(32 + 0.24 * (255 - 32), 86, accuracy: 0.6, "what it was, and read")
        XCTAssertEqual(dark.functionFill, dark.keyFill, "one fill for every key")
        // A pressed key is brighter glass, not a solid slab.
        XCTAssertEqual(alpha(dark.keyPressedFill), 0.30, accuracy: 0.001)
        XCTAssertEqual(dark.functionPressedFill, dark.keyPressedFill)

        let light = YapKeyboardSurfacePalette.resolve(
            appearance: .light, fallbackIsDark: false, overSystemBackdrop: true,
            accessibility: YapKeyboardAccessibility(), isGlassEra: true
        )
        XCTAssertEqual(alpha(light.keyFill), 0.78, accuracy: 0.001)
        XCTAssertEqual(white(light.keyFill), 1, accuracy: 0.001)
        XCTAssertEqual(alpha(light.keyPressedFill), 0.72, accuracy: 0.001)
        XCTAssertEqual(white(light.keyPressedFill), 0.76, accuracy: 0.001)
        XCTAssertEqual(light.functionFill, light.keyFill)

        // The candidate that will be applied sits in tinted glass too.
        XCTAssertEqual(alpha(YapKeyboardSurfacePalette.quickTypeActiveFill(isDark: true, translucent: true)), 0.16, accuracy: 0.001)
        XCTAssertEqual(alpha(YapKeyboardSurfacePalette.quickTypeActiveFill(isDark: false, translucent: true)), 0.08, accuracy: 0.001)
        XCTAssertEqual(white(YapKeyboardSurfacePalette.quickTypeActiveFill(isDark: false, translucent: true)), 0, accuracy: 0.001)

        XCTAssertEqual(dark.cornerRadius, 8.5)
        XCTAssertEqual(YapKeyboardSurfacePalette.glassEraKeycapCornerRadius, 8.5)
        XCTAssertEqual(dark.keyShadowOpacity, 0)
        XCTAssertNil(dark.keyStroke)
    }

    /// Solid everywhere transparency is not wanted or there is no glass to show.
    func testKeysAreSolidInTheSandboxAndForAnyoneWhoAsksForLessTransparency() {
        let asks: [(String, Bool, YapKeyboardAccessibility)] = [
            ("sandbox", false, YapKeyboardAccessibility()),
            ("reduce transparency", true, YapKeyboardAccessibility(reduceTransparency: true)),
            ("increase contrast", true, YapKeyboardAccessibility(increaseContrast: true))
        ]
        for (name, overSystem, accessibility) in asks {
            for isDark in [true, false] {
                let palette = YapKeyboardSurfacePalette.resolve(
                    appearance: isDark ? .dark : .light, fallbackIsDark: isDark,
                    overSystemBackdrop: overSystem, accessibility: accessibility, isGlassEra: true
                )
                XCTAssertEqual(alpha(palette.keyFill), 1, "\(name), dark \(isDark)")
                XCTAssertEqual(alpha(palette.keyPressedFill), 1, "\(name), dark \(isDark)")
                XCTAssertEqual(alpha(palette.functionFill), 1, "\(name), dark \(isDark)")
                XCTAssertFalse(palette.usesGlassPlates, name)
                XCTAssertEqual(alpha(palette.sandboxBackdrop), 1)
            }
        }
        XCTAssertNotNil(YapKeyboardSurfacePalette.resolve(
            appearance: .dark, fallbackIsDark: true, overSystemBackdrop: true,
            accessibility: YapKeyboardAccessibility(increaseContrast: true), isGlassEra: true
        ).keyStroke)
        XCTAssertEqual(alpha(YapKeyboardSurfacePalette.quickTypeActiveFill(isDark: true)), 1)
        XCTAssertEqual(alpha(YapKeyboardSurfacePalette.quickTypeActiveFill(isDark: false)), 1)
        // Before iOS 26 nothing is glass.
        let older = YapKeyboardSurfacePalette.resolve(
            appearance: .dark, fallbackIsDark: true, overSystemBackdrop: true,
            accessibility: YapKeyboardAccessibility(), isGlassEra: false
        )
        XCTAssertEqual(alpha(older.keyFill), 1)
        XCTAssertEqual(older.cornerRadius, 5)
    }

    /// The letters ask for the system keyboard's four rows, 205 pt, and a bar over them with
    /// room for its suggestions and the microphone: 44 pt and 6 pt more before the keys.
    func testNativeKeyboardAsksForItsRowsAndARoomyBar() throws {
        save(.abc)
        let host = makeHost()
        host.layOut(width: 402)
        XCTAssertEqual(host.askedHeight, 255)
        XCTAssertEqual(host.askedHeight, 44 + 6 + 205)
        // The whole of it takes touches, the gaps between the keycaps included.
        XCTAssertTrue(host.root.point(inside: CGPoint(x: 60.7, y: 100), with: nil))
        try assertFillsHost(host, width: 402, height: 255)
        let deck = try XCTUnwrap(host.surface).deck
        assertShowsEveryKey(deck, width: 402)
        // The bottom row reaches the keyboard's own bottom edge, and the bar is 44 pt.
        let space = try XCTUnwrap(deck.snapshot.key(.space))
        XCTAssertEqual(space.visualFrame.maxY, host.root.bounds.height, accuracy: 0.001)
        XCTAssertEqual(deck.snapshot.accessoryBarFrame.height, 44)
        XCTAssertEqual(try XCTUnwrap(deck.snapshot.key(typing: "q")).visualFrame.minY, 50)
        // The keys' touch plane starts a little inside the bar: a thumb that lands just
        // over the top row types, and does not tap a suggestion.
        XCTAssertTrue(deck.point(inside: CGPoint(x: 100, y: 42), with: nil))
        XCTAssertFalse(deck.point(inside: CGPoint(x: 100, y: 41), with: nil))
    }

    func testTheKeyboardReadsAndWritesTheStoreItIsMadeOn() throws {
        save(.abc)
        // Saved where the test said, and nowhere under an App Group.
        let saved = storeFolder.appendingPathComponent("\(YapSharedStore.keyboardPreferencesKey).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.path))
        XCTAssertFalse(saved.path.contains("/AppGroup/"))

        // The keyboard opens on what that store says, here and on a second store that
        // says otherwise: neither is the one the process would be given by default.
        XCTAssertFalse(try XCTUnwrap(makeHost().surface).deck.isHidden)
        let otherFolder = storeFolder.appendingPathComponent("other", isDirectory: true)
        let other = YapSharedStore(customContainerURL: otherFolder, customDefaults: UserDefaults(suiteName: defaultsSuite))
        var voice = YapKeyboardPreferences.default
        voice.defaultDeckMode = .voice
        XCTAssertTrue(other.saveKeyboardPreferences(voice))
        let host = KeyboardHost(store: other)
        XCTAssertTrue(try XCTUnwrap(host.surface).deck.isHidden)
        XCTAssertEqual(host.askedHeight, YapKeyboardMetrics.voiceDeckHeight)
    }

    // MARK: - Slide to Type's Word List

    /// The parsed word list and the decoder made with it are only kept where a word can
    /// be glided: short memory, a password field, Slide to Type switched off, the
    /// voice-only keyboard and the keyboard going away each let them go, and the next
    /// glide reads the list again.
    func testTheGlideWordListIsLetGoWhereverNothingIsGlidedAndReadAgainByTheNextGlide() throws {
        YapGlideLexicon.purgeCache()
        var settings = YapKeyboardRuntimeSettings.default
        settings.defaultToABC = true
        let bridge = YapInMemoryTextBridge(text: "")
        let session = YapKeyboardTypingSession(bridge: bridge, settings: settings)
        let prose = YapKeyboardFieldContext()
        let password = YapKeyboardFieldContext(traits: YapTextFieldTraits(isSecureTextEntry: true))
        session.begin(field: prose)

        let snapshot = YapTouchArbiter(layout: YapKeyLayoutRequest(availableWidth: 402)).snapshot
        let geometry = try XCTUnwrap(YapGlideKeyboardGeometry(snapshot: snapshot))
        func glide(_ word: String) -> Bool {
            session.glide(points: geometry.idealPath(for: word), snapshot: snapshot, now: YapKeyboardTypingSession.now())
        }
        func assertLetGo(_ what: String, line: UInt = #line) {
            XCTAssertFalse(session.holdsGlideDecoder, what, line: line)
            XCTAssertFalse(YapGlideLexicon.isEnglishCached, what, line: line)
        }
        func assertReadAgain(_ what: String, line: UInt = #line) {
            wait { YapGlideLexicon.isEnglishCached }
            XCTAssertTrue(YapGlideLexicon.isEnglishCached, what, line: line)
        }

        // Nothing is read until it is wanted.
        assertLetGo("before the first glide")
        XCTAssertTrue(glide("hello"))
        XCTAssertEqual(bridge.text.lowercased(), "hello")
        XCTAssertTrue(session.holdsGlideDecoder)
        XCTAssertTrue(YapGlideLexicon.isEnglishCached)

        // Short memory: the list and the decoder go, and what was typed is forgotten.
        weak var list: YapGlideLexicon?
        list = YapGlideLexicon.english
        XCTAssertNotNil(list)
        session.handleMemoryWarning()
        assertLetGo("short memory")
        XCTAssertNil(list, "freed, not only forgotten")
        XCTAssertEqual(session.coordinator.shadowEngine.shadow.tail, "")
        // The keyboard is still up. A finger starts to glide: the list is read while it
        // travels, and the word is typed when it lifts.
        session.glideBegan()
        XCTAssertTrue(glide("world"))
        XCTAssertEqual(bridge.text.lowercased(), "hello world")
        XCTAssertTrue(session.holdsGlideDecoder)
        XCTAssertTrue(YapGlideLexicon.isEnglishCached)

        // A warm-up still waiting its turn when memory runs short does not undo it.
        session.warmGlide()
        session.handleMemoryWarning()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        assertLetGo("a warm-up overtaken by short memory")

        // The field becomes a password field: nothing is glided there, and nothing kept.
        XCTAssertTrue(glide("thanks"))
        session.hostDidChange(field: password)
        assertLetGo("a password field")
        let typed = bridge.text
        XCTAssertFalse(session.allowsGlide)
        XCTAssertFalse(glide("apple"))
        session.glideBegan()
        session.warmGlide()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(bridge.text, typed)
        assertLetGo("still a password field")
        XCTAssertEqual(session.coordinator.shadowEngine.shadow.tail, "")
        // An ordinary field again: the list is read ahead of the first glide.
        session.hostDidChange(field: prose)
        assertReadAgain("out of the password field")

        // Slide to Type switched off in Settings, and on again.
        session.settings.glideTyping = false
        assertLetGo("Slide to Type off")
        session.settings.glideTyping = true
        assertReadAgain("Slide to Type on")

        // The voice-only keyboard has no letters to glide over.
        session.isDeckActive = false
        assertLetGo("voice-only")
        session.isDeckActive = true
        assertReadAgain("the letters again")

        // The keyboard goes away.
        XCTAssertTrue(glide("quick"))
        XCTAssertTrue(session.holdsGlideDecoder)
        session.end()
        assertLetGo("the keyboard gone")
        XCTAssertEqual(session.coordinator.shadowEngine.shadow.tail, "")
    }

    /// A warm-up is asked for and, before it has run, the keyboard stops being somewhere
    /// a word can be glided. Nothing is in memory yet, so there is nothing to free, but
    /// the warm-up must still be stopped: carried out late, it would read the word list
    /// in a password field, with Slide to Type off, or on the voice-only keyboard.
    func testAWarmUpStillWaitingWhenGlidingStopsNeverReadsTheWordList() throws {
        YapGlideLexicon.purgeCache()
        var settings = YapKeyboardRuntimeSettings.default
        settings.defaultToABC = true
        let session = YapKeyboardTypingSession(bridge: YapInMemoryTextBridge(text: ""), settings: settings)
        let prose = YapKeyboardFieldContext()
        let password = YapKeyboardFieldContext(traits: YapTextFieldTraits(isSecureTextEntry: true))
        // Warm-ups wait here until the test carries them out, as one does on a busy queue.
        var waiting: [@Sendable () -> Void] = []
        session.scheduleGlideWarmUp = { waiting.append($0) }
        func carryOutWhatWaits() {
            let late = waiting
            waiting = []
            late.forEach { $0() }
        }
        session.begin(field: prose)
        carryOutWhatWaits()
        YapGlideLexicon.purgeCache()

        let stops: [(what: String, stop: () -> Void, resume: () -> Void)] = [
            ("a password field", { session.hostDidChange(field: password) }, { session.hostDidChange(field: prose) }),
            ("Slide to Type off", { session.settings.glideTyping = false }, { session.settings.glideTyping = true }),
            ("voice-only", { session.isDeckActive = false }, { session.isDeckActive = true }),
        ]
        for (what, stop, resume) in stops {
            session.warmGlide()
            XCTAssertEqual(waiting.count, 1, what)
            XCTAssertFalse(YapGlideLexicon.isEnglishCached, what)
            XCTAssertFalse(session.holdsGlideDecoder, what)

            stop()
            XCTAssertEqual(waiting.count, 1, "nothing new is asked for: \(what)")
            carryOutWhatWaits()
            XCTAssertFalse(YapGlideLexicon.isEnglishCached, "read after gliding stopped: \(what)")
            // And asking again there does nothing.
            session.warmGlide()
            session.glideBegan()
            XCTAssertTrue(waiting.isEmpty, what)

            // Gliding is possible again: the list is asked for afresh, and this time read.
            resume()
            XCTAssertFalse(waiting.isEmpty, "after \(what)")
            carryOutWhatWaits()
            XCTAssertTrue(YapGlideLexicon.isEnglishCached, "after \(what)")
            YapGlideLexicon.purgeCache()
        }

        // The same with the real queue: asked for and overtaken in the same turn.
        let real = YapKeyboardTypingSession(bridge: YapInMemoryTextBridge(text: ""), settings: settings)
        real.begin(field: prose)
        for _ in 0..<50 {
            real.hostDidChange(field: prose)
            real.warmGlide()
            real.hostDidChange(field: password)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            XCTAssertFalse(YapGlideLexicon.isEnglishCached)
        }
        real.end()
    }

    /// A word only the user knows can be swiped once it has been typed twice. Privacy Lock
    /// going on has the open keyboard forget it, off the bar as well, and unlocking does
    /// not bring it back.
    func testPrivacyLockMakesAnOpenKeyboardForgetTheWordsTypedOnIt() throws {
        var settings = YapKeyboardRuntimeSettings.default
        settings.defaultToABC = true
        settings.autoCorrection = false
        let bridge = YapInMemoryTextBridge(text: "")
        let session = YapKeyboardTypingSession(bridge: bridge, settings: settings)
        session.begin(field: YapKeyboardFieldContext())
        let snapshot = YapTouchArbiter(layout: YapKeyLayoutRequest(availableWidth: 402)).snapshot
        let geometry = try XCTUnwrap(YapGlideKeyboardGeometry(snapshot: snapshot))
        func type(_ text: String) {
            for letter in text {
                let now = YapKeyboardTypingSession.now()
                if letter == " " {
                    session.space(now: now)
                } else {
                    session.character(String(letter), isShiftChord: false, now: now)
                }
            }
        }
        func swipedWord() -> String {
            let before = bridge.text
            session.glide(
                points: geometry.idealPath(for: "xylotest"), snapshot: snapshot, now: YapKeyboardTypingSession.now())
            return String(bridge.text.dropFirst(before.count)).lowercased()
        }
        func barShowsIt() -> Bool { String(describing: session.quickType).lowercased().contains("xylotest") }

        XCTAssertFalse(swipedWord().contains("xylotest"), "no list has it")
        type(" xylotest xylotest xylotest and ")
        XCTAssertTrue(swipedWord().contains("xylotest"), "typed often enough to be swiped")
        type(" xylot")
        wait { barShowsIt() }
        XCTAssertTrue(barShowsIt())

        session.isPrivacyLocked = true
        wait { !barShowsIt() }
        XCTAssertFalse(barShowsIt(), "still on the bar under the lock")
        session.isPrivacyLocked = false
        type(" ")
        XCTAssertFalse(swipedWord().contains("xylotest"), "came back after the lock")
        session.end()
    }

    /// The bar goes on to the next word as soon as one is swiped. Backspace takes the swipe back
    /// and pins the other words it could have been. They go with everything else when Privacy Lock
    /// goes on, and a tap where one was changes nothing.
    func testPrivacyLockTakesASwipedWordsAlternatesOffAnOpenKeyboard() throws {
        for predictiveBar in [true, false] {
            var settings = YapKeyboardRuntimeSettings.default
            settings.defaultToABC = true
            settings.autoCorrection = false
            settings.predictiveBar = predictiveBar
            let bridge = YapInMemoryTextBridge(text: "")
            let session = YapKeyboardTypingSession(bridge: bridge, settings: settings)
            session.begin(field: YapKeyboardFieldContext())
            let snapshot = YapTouchArbiter(layout: YapKeyLayoutRequest(availableWidth: 402)).snapshot
            let geometry = try XCTUnwrap(YapGlideKeyboardGeometry(snapshot: snapshot))
            // The same keys in the same order: one swipe is as good a match for either.
            for letter in "xylotest xylottest xylotest xylottest xylotest xylottest and " {
                let now = YapKeyboardTypingSession.now()
                if letter == " " {
                    session.space(now: now)
                } else {
                    session.character(String(letter), isShiftChord: false, now: now)
                }
            }
            let before = bridge.text
            session.glide(
                points: geometry.idealPath(for: "xylotest"), snapshot: snapshot, now: YapKeyboardTypingSession.now())
            let swiped = bridge.text.dropFirst(before.count).lowercased()
            XCTAssertTrue(swiped.contains("xylot"), swiped)
            XCTAssertNil(session.coordinator.pinnedQuickType, "nothing stands in the way of the next word")
            XCTAssertFalse(session.quickType.slots.contains { $0?.kind == .glide })

            func learnedOnBar() -> [Int] {
                session.quickType.slots.indices.filter {
                    session.quickType.slots[$0]?.text.lowercased().hasPrefix("xylot") == true
                }
            }
            let now = YapKeyboardTypingSession.now()
            session.backspaceDown(now: now)
            session.backspaceUp(now: now + 0.05)
            let text = bridge.text
            XCTAssertEqual(text, before, "the swipe is gone, whole")
            XCTAssertNotNil(session.coordinator.pinnedQuickType)
            XCTAssertFalse(learnedOnBar().isEmpty, "the other learned word is offered: \(session.quickType)")
            XCTAssertTrue(session.quickType.slots.compactMap { $0 }.allSatisfy { $0.kind == .glide })

            session.isPrivacyLocked = true
            XCTAssertEqual(learnedOnBar(), [], "gone at once")
            XCTAssertNil(session.coordinator.pinnedQuickType)
            for slot in 0..<3 { session.suggestionTapped(slot: slot) }
            XCTAssertEqual(bridge.text, text)
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            XCTAssertFalse(session.quickType.slots.contains { $0?.kind == .glide }, "nor when the next bar is ready")
            session.isPrivacyLocked = false
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            XCTAssertFalse(session.quickType.slots.contains { $0?.kind == .glide }, "nor after the lock")
            session.end()
        }
    }

    // MARK: - Voice-Only

    func testTheVoiceKeyboardFillsTheHostFromNoWidthAtAll() throws {
        save(.voice)
        let host = makeHost()
        // Before the host has laid it out there is no width, and that is not kept.
        XCTAssertEqual(host.root.frame.width, 0)
        XCTAssertEqual(host.askedHeight, YapKeyboardMetrics.voiceDeckHeight)

        for width in Self.widths {
            host.layOut(width: width)
            try assertFillsHost(host, width: width, height: YapKeyboardMetrics.voiceDeckHeight)
            XCTAssertTrue(try XCTUnwrap(host.surface).deck.isHidden)
        }
        // And narrower again: nothing is left at an earlier size.
        host.layOut(width: 320)
        try assertFillsHost(host, width: 320, height: YapKeyboardMetrics.voiceDeckHeight)
    }

    // MARK: - Native Keyboard

    func testNativeKeyboardHasEveryKeyOnceTheHostGivesItsWidth() throws {
        save(.abc)
        let host = makeHost()
        let deck = try XCTUnwrap(host.surface).deck
        // Chosen in Settings, so the letters are what the keyboard opens on.
        XCTAssertFalse(deck.isHidden)
        // With no width there is nothing to lay out: this is all Build 9 ever reached.
        XCTAssertTrue(deck.snapshot.isCollapsed)
        XCTAssertTrue(deck.snapshot.keys.isEmpty)

        for width in Self.widths {
            host.layOut(width: width)
            let height = YapKeyLayoutEngine.preferredHeight(availableWidth: width, isCompactLandscape: false)
            XCTAssertEqual(host.askedHeight, height, "\(width)")
            try assertFillsHost(host, width: width, height: height)
            assertShowsEveryKey(deck, width: width)
        }
    }

    func testSwitchingModeWhileUpChangesTheKeysAndTheHeight() throws {
        save(.voice)
        let host = makeHost()
        let width: CGFloat = 402
        host.layOut(width: width)
        let deck = try XCTUnwrap(host.surface).deck
        XCTAssertTrue(deck.isHidden)

        // Native Keyboard is chosen in Yap while this keyboard is up.
        let letters = YapKeyLayoutEngine.preferredHeight(availableWidth: width, isCompactLandscape: false)
        save(.abc)
        wait { !deck.isHidden && host.askedHeight == letters }
        XCTAssertEqual(host.askedHeight, letters)
        host.layOut(width: width)
        try assertFillsHost(host, width: width, height: letters)
        assertShowsEveryKey(deck, width: width)

        // And back.
        save(.voice)
        wait { deck.isHidden && host.askedHeight == YapKeyboardMetrics.voiceDeckHeight }
        XCTAssertTrue(deck.isHidden)
        host.layOut(width: width)
        try assertFillsHost(host, width: width, height: YapKeyboardMetrics.voiceDeckHeight)
    }

    // MARK: - Themes

    /// Settings → Keyboard → Theme, as Yap would save it: into this test's store.
    private func save(theme: YapKeyboardThemeID, appearance: YapKeyboardThemeAppearance) {
        var preferences = YapKeyboardPreferences.default
        preferences.defaultDeckMode = .abc
        preferences.themeID = theme
        preferences.themeAppearance = appearance
        XCTAssertTrue(store.saveKeyboardPreferences(preferences))
    }

    /// The keycap layers that are on screen: the first container the deck draws into.
    private func keycaps(of deck: YapKeyDeckSurfaceView) -> [CALayer] {
        (deck.layer.sublayers?.first?.sublayers ?? []).filter { !$0.isHidden }
    }

    /// How many different images those keycaps show between them.
    private func imageCount(_ caps: [CALayer]) -> Int {
        Set(caps.compactMap { $0.contents.map { ObjectIdentifier($0 as AnyObject) } }).count
    }

    /// The real controller, as the extension makes it, wearing a theme: the tray is painted
    /// behind all three layers, and every key is one of a handful of images drawn once.
    func testAThemedKeyboardPaintsItsTrayAndDrawsEveryKeyFromAFewImages() throws {
        YapKeycapSculptor.shared.purge()
        save(theme: .bramsOrange, appearance: .dark)
        let host = makeHost()
        let width: CGFloat = 402
        host.layOut(width: width)
        let surface = try XCTUnwrap(host.surface)
        let deck = surface.deck
        assertShowsEveryKey(deck, width: width)

        let variant = YapKeyboardTheme.variant(.bramsOrange, isDark: true)
        XCTAssertEqual(deck.palette.theme, variant)
        XCTAssertEqual(deck.palette.surfaceStyle, .pbtDish)
        XCTAssertTrue(deck.palette.isDark)
        // The tray: the theme's own color, a tint of the system's glass or, on glass of the
        // other kind, all of it, and none of it at the bottom edge.
        let shades = try XCTUnwrap(trayGradient(of: surface).colors as? [CGColor])
        let tray = YapThemeColor(UIColor(cgColor: try XCTUnwrap(shades.max { $0.alpha < $1.alpha })))
        let wanted = try XCTUnwrap(variant.tray)
        XCTAssertEqual(shades.last?.alpha, 0)
        XCTAssertEqual(tray.red, wanted.red, accuracy: 0.004)
        XCTAssertEqual(tray.green, wanted.green, accuracy: 0.004)
        XCTAssertEqual(tray.blue, wanted.blue, accuracy: 0.004)
        XCTAssertEqual(tray.alpha, try XCTUnwrap(deck.palette.tray.color).alpha, accuracy: 0.004)

        // One layer a key, showing an image stretched by its middle: no fill, border,
        // shadow or mask of its own for the compositor to work out.
        let caps = keycaps(of: deck)
        XCTAssertEqual(caps.count, deck.snapshot.keys.filter { $0.role != .blank }.count)
        for cap in caps {
            XCTAssertNotNil(cap.contents)
            XCTAssertNil(cap.backgroundColor)
            XCTAssertNil(cap.shadowPath)
            XCTAssertEqual(cap.shadowOpacity, 0)
            XCTAssertEqual(cap.borderWidth, 0)
            XCTAssertNil(cap.mask)
            XCTAssertFalse(cap.shouldRasterize)
            XCTAssertGreaterThan(cap.contentsCenter.width, 0)
            XCTAssertLessThan(cap.contentsCenter.width, 0.2)
        }
        // Letters, modifiers, the vermilion of Space and Delete, and Shift while it is
        // armed for the first capital: thirty-odd keys, at most five images.
        let shown = imageCount(caps)
        XCTAssertGreaterThanOrEqual(shown, 3)
        XCTAssertLessThanOrEqual(shown, 5)
        // Held with them, drawn as the theme went up and not yet on any key: each one's
        // pressed twin, Shift at rest, and the microphone while it is live. Nothing else.
        let reachable = YapKeycapRenderer.reachableCapSpecs(
            palette: deck.palette, displayScale: max(deck.traitCollection.displayScale, 1)
        )
        XCTAssertEqual(YapKeycapSculptor.shared.count, reachable.count)
        XCTAssertLessThanOrEqual(reachable.count, 10)
        let image = try XCTUnwrap(caps.first?.contents.map { $0 as! CGImage })
        XCTAssertLessThanOrEqual(image.width * image.height * 4, 48 * 1024, "one keycap image is under 48 KB")

        // Laid out again at another width, nothing new is drawn: the same images stretch.
        let drawn = YapKeycapSculptor.shared.count
        host.layOut(width: 390)
        host.layOut(width: 402)
        XCTAssertEqual(YapKeycapSculptor.shared.count, drawn)
        XCTAssertEqual(imageCount(keycaps(of: deck)), shown)
    }

    func testChangingTheThemeWhileUpRedrawsTheKeysAndTheTray() throws {
        save(theme: .porcelainSculpt, appearance: .light)
        let host = makeHost()
        let width: CGFloat = 402
        host.layOut(width: width)
        let surface = try XCTUnwrap(host.surface)
        let deck = surface.deck
        XCTAssertEqual(deck.palette.theme, YapKeyboardTheme.variant(.porcelainSculpt, isDark: false))
        XCTAssertEqual(deck.palette.surfaceStyle, .sculptedBevel)
        XCTAssertNotNil(try trayGradient(of: surface).colors)
        let height = host.askedHeight

        // Held to Dark in Yap while this keyboard is up.
        save(theme: .porcelainSculpt, appearance: .dark)
        wait { deck.palette.isDark }
        XCTAssertEqual(deck.palette.theme, YapKeyboardTheme.variant(.porcelainSculpt, isDark: true))
        XCTAssertLessThan(try XCTUnwrap(deck.palette.tray.color).luminance, 0.02)
        XCTAssertNotNil(try trayGradient(of: surface).colors)

        // Blank: the letters lose their legends, and nothing about the layout moves.
        save(theme: .blank, appearance: .dark)
        wait { deck.palette.theme.themeID == .blank }
        XCTAssertTrue(deck.palette.theme.hidesLetterLegends)
        // The symbols on its function keys are whispered, and no fainter than can be read.
        XCTAssertEqual(
            Double(deck.palette.functionLegendOpacity),
            YapKeyboardTheme.variant(.blank, isDark: true).functionLegendOpacity, accuracy: 0.001
        )
        XCTAssertLessThan(deck.palette.functionLegendOpacity, 1)
        XCTAssertGreaterThan(deck.palette.functionLegendOpacity, 0.5)
        XCTAssertEqual(host.askedHeight, height)
        assertShowsEveryKey(deck, width: width)

        // Back to System Glass: flat fills on the system's own material, and no tray.
        save(theme: .systemGlass, appearance: .automatic)
        wait { deck.palette.theme.themeID == .systemGlass }
        XCTAssertEqual(deck.palette.surfaceStyle, .flatGlass)
        XCTAssertNil(try trayGradient(of: surface).colors)
        XCTAssertNil(surface.view.backgroundColor)
        for cap in keycaps(of: deck) {
            XCTAssertNil(cap.contents)
            XCTAssertNotNil(cap.backgroundColor)
        }
        XCTAssertEqual(host.askedHeight, height)
    }

    // MARK: - Nothing Drawn While Typing

    /// A palette for `theme` as the extension resolves one, over the system's material.
    private func palette(
        _ theme: YapKeyboardThemeID, isDark: Bool, increaseContrast: Bool = false
    ) -> YapKeyboardSurfacePalette {
        YapKeyboardSurfacePalette.resolve(
            appearance: isDark ? .dark : .light,
            fallbackIsDark: isDark,
            overSystemBackdrop: true,
            accessibility: YapKeyboardAccessibility(increaseContrast: increaseContrast),
            theme: theme
        )
    }

    /// The letters, numbers and symbols of a 402 pt keyboard with a Mic key, and the
    /// letters again for a field whose Return is Go.
    private func layouts() -> [YapKeyLayoutSnapshot] {
        var all = [YapKeyboardLayer.letters, .numbers, .symbols].map {
            YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 402, layer: $0, showsGlobe: true, showsMic: true))
        }
        all.append(YapKeyLayoutEngine.layout(
            YapKeyLayoutRequest(availableWidth: 402, layer: .letters, returnKeyType: .go, showsMic: true)
        ))
        return all
    }

    private func state(
        _ palette: YapKeyboardSurfacePalette, shift: YapShiftState = .off, isShiftHeld: Bool = false,
        voice: YapKeyboardVoicePhase = .ready
    ) -> YapKeycapRenderState {
        YapKeycapRenderState(
            palette: palette, shiftState: shift, isShiftHeld: isShiftHeld,
            isUppercase: isShiftHeld || shift.isUppercase, pressed: [], displayScale: 3, voicePhase: voice
        )
    }

    /// The keycap layer a renderer draws `role` on, in a snapshot it has just rendered.
    private func cap(of role: YapKeyRole, in snapshot: YapKeyLayoutSnapshot, _ renderer: YapKeycapRenderer) throws -> CALayer {
        let keys = snapshot.keys.filter { $0.role != .blank }
        let index = try XCTUnwrap(keys.firstIndex { $0.role == role })
        return try XCTUnwrap(renderer.capsContainer.sublayers)[index]
    }

    /// Everything a keyboard does to its keys between coming up and going away: every
    /// state of Shift, held and not, on every layer; every voice phase; a named Return;
    /// and a finger on every key.
    private func typeEverything(
        on renderer: YapKeycapRenderer, palette: YapKeyboardSurfacePalette, layouts: [YapKeyLayoutSnapshot]
    ) {
        let phases: [YapKeyboardVoicePhase] = [
            .ready, .connecting, .listening(hold: false), .listening(hold: true), .processing,
            .needsWake, .needsFullAccess
        ]
        for snapshot in layouts {
            for shift in YapShiftState.allCases {
                for isHeld in [false, true] {
                    renderer.render(snapshot, state: state(palette, shift: shift, isShiftHeld: isHeld))
                    for key in snapshot.keys {
                        renderer.setPressed(true, keyID: key.id)
                        renderer.setPressed(false, keyID: key.id)
                    }
                }
            }
            for phase in phases {
                renderer.render(snapshot, state: state(palette, voice: phase))
                for key in snapshot.keys where key.role == .mic {
                    renderer.setPressed(true, keyID: key.id)
                    renderer.setPressed(false, keyID: key.id)
                }
            }
        }
    }

    /// Round 1 of the review: Shift's white cap was drawn the first time Shift was tapped,
    /// between two keystrokes. Now a theme's caps are all drawn when it is first put up,
    /// and nothing a key can turn into is left to draw afterwards.
    func testOnceAThemeIsUpShiftAndEveryOtherKeyDrawNothingNew() throws {
        let sculptor = YapKeycapSculptor.shared
        let layouts = layouts()
        let letters = layouts[0]
        for theme in YapKeyboardThemeID.allCases where !theme.isGlass {
            for isDark in [false, true] {
                for increaseContrast in [false, true] {
                    let name = "\(theme.rawValue) \(isDark ? "dark" : "light")\(increaseContrast ? " increased" : "")"
                    let palette = palette(theme, isDark: isDark, increaseContrast: increaseContrast)
                    XCTAssertTrue(palette.surfaceStyle.isSculpted, name)
                    sculptor.purge()
                    XCTAssertEqual(sculptor.count, 0)

                    // The keyboard comes up: letters, Shift off, a plain Return, a cold Mic.
                    let renderer = YapKeycapRenderer()
                    renderer.render(letters, state: state(palette))
                    let caps = sculptor.drawCount
                    let symbols = renderer.symbolDrawCount
                    let held = sculptor.count
                    // Seven kinds of cap at the outside, each at rest and pressed, and one more for
                    // each key the theme sets apart.
                    let apart = palette.keycaps.count * 2 + (palette.keycaps[.shift] == nil ? 0 : 2)
                    XCTAssertEqual(held, renderer.warmedCaps.count, name)
                    XCTAssertGreaterThanOrEqual(held, 6, name)
                    XCTAssertLessThanOrEqual(held, 14 + apart, name)
                    XCTAssertLessThanOrEqual(held, 24, name)
                    XCTAssertEqual(Set(renderer.warmedCaps).count, held, "\(name): no image twice")
                    let atRest = try XCTUnwrap(cap(of: .shift, in: letters, renderer).contents) as AnyObject

                    // Shift is tapped: its cap is another image, and it was already there.
                    renderer.render(letters, state: state(palette, shift: .manualOnce))
                    let on = try XCTUnwrap(cap(of: .shift, in: letters, renderer).contents) as AnyObject
                    XCTAssertFalse(on === atRest, "\(name): Shift while on wears a cap of its own")
                    XCTAssertEqual(sculptor.drawCount, caps, "\(name): the first Shift drew a cap")
                    XCTAssertEqual(renderer.symbolDrawCount, symbols, "\(name): the first Shift drew a symbol")
                    // Twice for Caps Lock, and off again.
                    renderer.render(letters, state: state(palette, shift: .capsLock))
                    let locked = try XCTUnwrap(cap(of: .shift, in: letters, renderer).contents) as AnyObject
                    XCTAssertTrue(locked === on, name)
                    renderer.render(letters, state: state(palette))
                    XCTAssertTrue(try XCTUnwrap(cap(of: .shift, in: letters, renderer).contents) as AnyObject === atRest, name)
                    XCTAssertEqual(sculptor.drawCount, caps, name)
                    XCTAssertEqual(renderer.symbolDrawCount, symbols, name)

                    // And everything else a keyboard does while it is up.
                    typeEverything(on: renderer, palette: palette, layouts: layouts)
                    XCTAssertEqual(sculptor.drawCount, caps, "\(name): a cap was drawn while typing")
                    XCTAssertEqual(renderer.symbolDrawCount, symbols, "\(name): a symbol was drawn while typing")
                    XCTAssertEqual(sculptor.count, held, name)

                    // Memory runs short: the theme that is up is kept, so the next key
                    // still draws nothing.
                    renderer.purge()
                    XCTAssertEqual(sculptor.count, held, name)
                    renderer.render(letters, state: state(palette, shift: .manualOnce))
                    XCTAssertEqual(sculptor.drawCount, caps, name)
                }
            }
        }

        // System Glass has no images at all, and its Shift symbols are warmed the same.
        sculptor.purge()
        let glass = palette(.systemGlass, isDark: true)
        let renderer = YapKeycapRenderer()
        renderer.render(letters, state: state(glass))
        XCTAssertTrue(renderer.warmedCaps.isEmpty)
        let drawn = sculptor.drawCount
        let symbols = renderer.symbolDrawCount
        typeEverything(on: renderer, palette: glass, layouts: [letters])
        XCTAssertEqual(sculptor.drawCount, drawn)
        XCTAssertEqual(sculptor.count, 0)
        XCTAssertEqual(renderer.symbolDrawCount, symbols)
    }

    /// Every function key in a look of its own, on every kind of keycap: all of them are drawn
    /// when the keyboard comes up, and there are never more than 24.
    func testSevenStyledKeysAreWarmedAndHoldAtMostTwentyFourImages() throws {
        let sculptor = YapKeycapSculptor.shared
        let layouts = layouts()
        let looks: [(YapFunctionKey, YapFunctionKeyStyle)] = [
            (.shift, YapFunctionKeyStyle(color: .swatch(.cobalt))),
            (.mode, YapFunctionKeyStyle(color: .swatch(.matcha), finish: .outline)),
            (.globe, YapFunctionKeyStyle(color: .swatch(.rose), finish: .tintedGlass)),
            (.mic, YapFunctionKeyStyle(color: .swatch(.vermilion))),
            (.space, YapFunctionKeyStyle(color: .swatch(.brass))),
            (.returnKey, YapFunctionKeyStyle(color: .borrowed(.leicaNoctilux))),
            (.delete, YapFunctionKeyStyle(color: .custom(hex: 0x777777), finish: .contrastDark))
        ]
        let craft = YapKeycapCraftConfig(functionKeys: YapFunctionKeyCustomization(Dictionary(uniqueKeysWithValues: looks)))
        for theme in YapKeyboardThemeID.allCases {
            for increaseContrast in [false, true] {
                let name = "\(theme.rawValue)\(increaseContrast ? " increased" : "")"
                let palette = YapKeyboardSurfacePalette.resolve(
                    appearance: .light, fallbackIsDark: false, overSystemBackdrop: true,
                    accessibility: YapKeyboardAccessibility(increaseContrast: increaseContrast), theme: theme, craft: craft
                )
                // A key borrowed from the theme that is up is that theme's own.
                XCTAssertEqual(palette.keycaps.count, theme == .leicaNoctilux ? 6 : 7, name)
                XCTAssertTrue(palette.keycaps.values.allSatisfy(\.isCustom), name)
                XCTAssertTrue(palette.keycaps.values.allSatisfy { $0.rest.fill.cgColor.alpha == 1 }, "\(name): opaque")
                sculptor.purge()
                let renderer = YapKeycapRenderer()
                renderer.render(layouts[0], state: state(palette))
                let (caps, symbols, held) = (sculptor.drawCount, renderer.symbolDrawCount, sculptor.count)
                XCTAssertLessThanOrEqual(held, 24, name)
                XCTAssertEqual(held == 0, theme.isGlass, name)
                for shift in [YapShiftState.manualOnce, .capsLock, .off] {
                    renderer.render(layouts[0], state: state(palette, shift: shift))
                }
                typeEverything(on: renderer, palette: palette, layouts: layouts)
                XCTAssertEqual(sculptor.drawCount, caps, "\(name): a cap was drawn while typing")
                XCTAssertEqual(renderer.symbolDrawCount, symbols, "\(name): a symbol was drawn while typing")
                XCTAssertEqual(sculptor.count, held, name)
            }
        }
        sculptor.purge()
    }

    /// The live microphone is filled with Yap's orange whatever was chosen for it, and at rest a
    /// vermilion one is an outline.
    func testAStyledMicrophoneIsYapsOrangeOnlyWhileItListens() throws {
        let letters = layouts()[0]
        let craft = YapKeycapCraftConfig(functionKeys: YapFunctionKeyCustomization([
            .mic: YapFunctionKeyStyle(color: .swatch(.vermilion))
        ]))
        // Flat keys, so the fill can be read off the layer.
        let palette = YapKeyboardSurfacePalette.resolve(
            appearance: .light, fallbackIsDark: false, overSystemBackdrop: false, accessibility: YapKeyboardAccessibility(),
            isGlassEra: true, theme: .systemGlass, craft: craft
        )
        let renderer = YapKeycapRenderer()
        renderer.render(letters, state: state(palette))
        let mic = try cap(of: .mic, in: letters, renderer)
        let own = try XCTUnwrap(palette.keycaps[.mic])
        XCTAssertEqual(mic.backgroundColor, own.rest.fill.cgColor)
        XCTAssertEqual(mic.borderWidth, 1.5, accuracy: 0.01)
        XCTAssertFalse(YapKeycapInk.looksLive(YapThemeColor(own.rest.fill)))
        renderer.render(letters, state: state(palette, voice: .listening(hold: false)))
        XCTAssertEqual(mic.backgroundColor, YapKeyboardVoiceAccent.fill.cgColor)
        XCTAssertEqual(mic.borderWidth, 0)
        renderer.render(letters, state: state(palette))
        XCTAssertEqual(mic.backgroundColor, own.rest.fill.cgColor)
    }

    /// Blank whispers its symbols. One the user gave a color of its own is printed out loud.
    func testAStyledKeyIsNotWhispered() throws {
        let palette = YapKeyboardSurfacePalette.resolve(
            appearance: .light, fallbackIsDark: false, overSystemBackdrop: true, accessibility: YapKeyboardAccessibility(),
            theme: .blank,
            craft: YapKeycapCraftConfig(functionKeys: YapFunctionKeyCustomization([
                .delete: YapFunctionKeyStyle(color: .swatch(.cobalt))
            ]))
        )
        XCTAssertLessThan(palette.functionLegendOpacity, 1)
        XCTAssertEqual(palette.keycaps[.delete]?.isCustom, true)
        XCTAssertEqual(palette.keycaps.count, 1)
    }

    /// Settings changes one key while the keyboard is up: that key's caps are drawn, and every
    /// letter keeps the image it had.
    func testStylingOneKeyWhileUpDrawsNoLetterCapAgain() throws {
        let sculptor = YapKeycapSculptor.shared
        sculptor.purge()
        let letters = layouts()[0]
        let plain = palette(.porcelainSculpt, isDark: false)
        let renderer = YapKeycapRenderer()
        renderer.render(letters, state: state(plain))
        let drawn = sculptor.drawCount
        let letter = try XCTUnwrap(cap(of: .character, in: letters, renderer).contents) as AnyObject
        let delete = try XCTUnwrap(cap(of: .delete, in: letters, renderer).contents) as AnyObject
        let styled = YapKeyboardSurfacePalette.resolve(
            appearance: .light, fallbackIsDark: false, overSystemBackdrop: true, accessibility: YapKeyboardAccessibility(),
            theme: .porcelainSculpt,
            craft: YapKeycapCraftConfig(functionKeys: YapFunctionKeyCustomization([
                .delete: YapFunctionKeyStyle(color: .borrowed(.bramsOrange))
            ]))
        )
        renderer.render(letters, state: state(styled))
        XCTAssertEqual(sculptor.drawCount, drawn + 2, "one cap, at rest and pressed")
        XCTAssertTrue(try XCTUnwrap(cap(of: .character, in: letters, renderer).contents) as AnyObject === letter)
        XCTAssertFalse(try XCTUnwrap(cap(of: .delete, in: letters, renderer).contents) as AnyObject === delete)
        sculptor.purge()
    }

    /// The faces the themes ask for are on every iPhone, and none of the new ones is the plain
    /// system face under another name.
    func testEveryLegendFaceIsAFaceOfItsOwn() throws {
        let themes: [(YapKeyboardThemeID, YapKeycapLegendDesign)] = [
            (.porcelainSculpt, .system), (.amberCRT, .monospaced), (.seafoam, .rounded), (.urushi, .serif),
            (.titanium, .condensed), (.valentine, .typewriter)
        ]
        XCTAssertEqual(Set(themes.map(\.1)), Set(YapKeycapLegendDesign.allCases))
        var names: Set<String> = []
        for (theme, design) in themes {
            let palette = palette(theme, isDark: true)
            XCTAssertEqual(palette.theme.legendDesign, design)
            let font = palette.legendFont(ofSize: 22)
            names.insert(font.fontName)
            XCTAssertGreaterThan(font.pointSize, 15, design.rawValue)
            // It fits the key it is printed on.
            XCTAssertLessThan(font.lineHeight, 43, design.rawValue)
        }
        XCTAssertEqual(names.count, 6, "\(names)")
        XCTAssertTrue(names.contains { $0.hasPrefix("DINCondensed") })
        XCTAssertTrue(names.contains { $0.hasPrefix("AmericanTypewriter") })
    }

    /// The control for the test above: with warming off, as Round 1 had it, the first
    /// Shift does draw. If this stops holding, the counters no longer tell the two apart.
    func testWithoutWarmingTheFirstShiftDrawsItsCap() throws {
        let sculptor = YapKeycapSculptor.shared
        let letters = layouts()[0]
        for theme in [YapKeyboardThemeID.bramsOrange, .porcelainSculpt, .swissGrid] {
            sculptor.purge()
            let palette = palette(theme, isDark: true)
            let renderer = YapKeycapRenderer()
            renderer.prewarms = false
            renderer.render(letters, state: state(palette))
            XCTAssertTrue(renderer.warmedCaps.isEmpty)
            let caps = sculptor.drawCount
            let symbols = renderer.symbolDrawCount
            renderer.render(letters, state: state(palette, shift: .manualOnce))
            XCTAssertGreaterThan(sculptor.drawCount, caps, theme.rawValue)
            XCTAssertGreaterThan(renderer.symbolDrawCount, symbols, theme.rawValue)
        }
        sculptor.purge()
    }

    /// The real controller, as the extension makes it: every cap of its theme is held
    /// once it is laid out, and typing, the microphone and a memory warning draw nothing.
    func testTheRealKeyboardWarmsEveryCapWhenAThemeGoesUp() throws {
        let sculptor = YapKeycapSculptor.shared
        sculptor.purge()
        save(theme: .bramsOrange, appearance: .dark)
        let host = makeHost()
        let width: CGFloat = 402
        host.layOut(width: width)
        let deck = try XCTUnwrap(host.surface).deck
        assertShowsEveryKey(deck, width: width)

        let reachable = YapKeycapRenderer.reachableCapSpecs(
            palette: deck.palette, displayScale: max(deck.traitCollection.displayScale, 1)
        )
        // Letters, modifiers, vermilion Space and Delete, Return as a plain key and as
        // Go, Shift while on, and the live microphone.
        XCTAssertEqual(sculptor.count, reachable.count)
        XCTAssertGreaterThanOrEqual(reachable.count, 10)
        XCTAssertLessThanOrEqual(reachable.count, 14)
        let drawn = sculptor.drawCount

        func redraw() {
            deck.setNeedsLayout()
            deck.layoutIfNeeded()
        }
        // A letter is typed, which spends a Shift that was armed for the first capital.
        let before = deck.session.shiftState
        _ = deck.session.character("a", isShiftChord: false, now: YapKeyboardTypingSession.now())
        redraw()
        if before.isUppercase {
            XCTAssertFalse(deck.session.shiftState.isUppercase)
        }
        XCTAssertEqual(sculptor.drawCount, drawn)
        // The microphone goes live and comes back.
        deck.session.voicePhase = .listening(hold: false)
        redraw()
        deck.session.voicePhase = .processing
        redraw()
        deck.session.voicePhase = .ready
        redraw()
        XCTAssertEqual(sculptor.drawCount, drawn)
        // Another width: the same images stretch.
        host.layOut(width: 390)
        host.layOut(width: width)
        XCTAssertEqual(sculptor.drawCount, drawn)
        // A memory warning keeps the caps that are up.
        deck.purgeCaches()
        redraw()
        XCTAssertEqual(sculptor.drawCount, drawn)
        XCTAssertEqual(sculptor.count, reachable.count)

        // Another theme is the one time more are drawn: all of its own, at once, and the
        // table holds no more than two themes' worth.
        save(theme: .porcelainSculpt, appearance: .light)
        wait { deck.palette.theme.themeID == .porcelainSculpt }
        redraw()
        let porcelain = YapKeycapRenderer.reachableCapSpecs(
            palette: deck.palette, displayScale: max(deck.traitCollection.displayScale, 1)
        )
        XCTAssertEqual(sculptor.drawCount, drawn + porcelain.count)
        XCTAssertLessThanOrEqual(sculptor.count, 28)
        let afterSwitch = sculptor.drawCount
        _ = deck.session.character("b", isShiftChord: false, now: YapKeyboardTypingSession.now())
        redraw()
        XCTAssertEqual(sculptor.drawCount, afterSwitch)
        sculptor.purge()
    }

    // MARK: - Blank, As It Is Drawn

    /// Where a point along one side of a stretched keycap layer falls in its image, in
    /// pixels: the two ends keep their size and the middle is stretched between them.
    private func imagePixel(_ position: CGFloat, length: CGFloat, image: Int, lead: CGFloat, trail: CGFloat) -> Int {
        let size = CGFloat(image)
        let pixel: CGFloat
        if position < lead {
            pixel = position
        } else if position > length - trail {
            pixel = size - (length - position)
        } else {
            pixel = lead + (position - lead) / max(length - lead - trail, 1) * (size - lead - trail)
        }
        return min(max(Int(pixel), 0), image - 1)
    }

    /// The color of a keycap image in the middle, or under `point` of the layer showing
    /// it: the face a legend is printed on, as the sculptor shaded it, which is not quite
    /// the fill it was asked for.
    private func face(of cap: CALayer, at point: CGPoint? = nil) throws -> YapThemeColor {
        let image = try XCTUnwrap(cap.contents.map { $0 as! CGImage })
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try XCTUnwrap(CGContext(
            data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        var x = Int(cap.contentsCenter.midX * CGFloat(image.width))
        var y = Int(cap.contentsCenter.midY * CGFloat(image.height))
        if let point {
            let scale = cap.contentsScale
            let center = cap.contentsCenter
            let width = CGFloat(image.width)
            let height = CGFloat(image.height)
            x = imagePixel(
                point.x * scale, length: cap.bounds.width * scale, image: image.width,
                lead: center.minX * width, trail: (1 - center.maxX) * width
            )
            // The bitmap's first row is the top of the cap.
            y = imagePixel(
                point.y * scale, length: cap.bounds.height * scale, image: image.height,
                lead: center.minY * height, trail: (1 - center.maxY) * height
            )
        }
        let at = (y * image.width + x) * 4
        XCTAssertEqual(pixels[at + 3], 255, "the face is opaque")
        return YapThemeColor(
            red: Double(pixels[at]) / 255, green: Double(pixels[at + 1]) / 255, blue: Double(pixels[at + 2]) / 255
        )
    }

    /// What is printed on each key the renderer has just drawn, opacity and all, by key.
    /// A renderer makes four glyph layers a key, in order, before any other: the legend,
    /// the keypad letters, the symbol and the Mic key's dot.
    private func legends(
        in snapshot: YapKeyLayoutSnapshot, _ renderer: YapKeycapRenderer
    ) throws -> [(key: YapKeySpec, cap: CALayer, ink: YapThemeColor?)] {
        let keys = snapshot.keys.filter { $0.role != .blank }
        let caps = try XCTUnwrap(renderer.capsContainer.sublayers)
        let glyphs = try XCTUnwrap(renderer.glyphContainer.sublayers)
        XCTAssertGreaterThanOrEqual(glyphs.count, keys.count * 4)
        return try keys.enumerated().map { index, key in
            let text = try XCTUnwrap(glyphs[index * 4] as? CATextLayer)
            let symbol = glyphs[index * 4 + 2]
            var ink: YapThemeColor?
            if !symbol.isHidden, let color = symbol.backgroundColor {
                let printed = YapThemeColor(UIColor(cgColor: color))
                ink = printed.opacity(printed.alpha * Double(symbol.opacity))
            } else if !text.isHidden, let color = text.foregroundColor {
                let printed = YapThemeColor(UIColor(cgColor: color))
                ink = printed.opacity(printed.alpha * Double(text.opacity))
            }
            return (key, caps[index], ink)
        }
    }

    /// Round 1 of the review: Blank printed Delete, Shift, 123 and Return at 35%, which
    /// came out at 1.65 to 1 on its chalk caps and 2.18 on its obsidian ones. Round 2: the
    /// dash on F and J was 3.34 on Dark's cap as it is drawn, whose top is lighter than
    /// its fill, and 14.91 with Increase Contrast on. Measured here off the layers and
    /// the keycap image the real renderer draws: 3.5 to 1 for every whispered symbol and
    /// both dashes, and 15 to 1 with Increase Contrast on.
    func testBlanksSymbolsReadOnTheCapAsItIsDrawn() throws {
        let layouts = layouts()
        for isDark in [false, true] {
            for increaseContrast in [false, true] {
                let name = "blank \(isDark ? "dark" : "light")\(increaseContrast ? " increased" : "")"
                let palette = palette(.blank, isDark: isDark, increaseContrast: increaseContrast)
                let variant = palette.theme
                // The whispered symbols and the dashes; a Return the field has named is an
                // accent cap of its own, printed in full, and held to what any symbol is.
                let whisperFloor = increaseContrast ? 15.0 : 3.5
                let accentFloor = increaseContrast ? YapKeyboardLegibility.text : YapKeyboardLegibility.symbol
                var functionKeys = 0
                var dashes = 0
                var lowest = Double.infinity
                for snapshot in layouts {
                    // A renderer of its own for each layout, so its layers are in order.
                    let renderer = YapKeycapRenderer()
                    renderer.render(snapshot, state: state(palette))
                    let drawn = try legends(in: snapshot, renderer)
                    for (key, cap, ink) in drawn {
                        let face = try face(of: cap)
                        switch key.role {
                        case .character:
                            let isLetter = key.label.count == 1 && key.label.first?.isLetter == true
                            if isLetter {
                                XCTAssertNil(ink, "\(name): \(key.label) is blank")
                                // What YapCore says a letter cap's top is, is what is drawn.
                                let said = variant.legendBackdrop(.alpha, increaseContrast: increaseContrast)
                                for (drawn, model) in [(face.red, said.red), (face.green, said.green), (face.blue, said.blue)] {
                                    XCTAssertEqual(drawn, model, accuracy: 2.0 / 255, "\(name) \(key.label)")
                                }
                            } else {
                                // Numbers and punctuation print in full.
                                let printed = try XCTUnwrap(ink, "\(name) \(key.label)")
                                XCTAssertGreaterThanOrEqual(printed.compositedContrast(on: face), 4.5, "\(name) \(key.label)")
                            }
                        case .space, .blank:
                            XCTAssertNil(ink, name)
                        default:
                            // Shift, Delete, 123, Globe, the microphone and Return.
                            let printed = try XCTUnwrap(ink, "\(name) \(key.role)")
                            let isWhispered = snapshot.returnKey.type == .default || key.role != .return
                            let contrast = printed.compositedContrast(on: face)
                            XCTAssertGreaterThanOrEqual(
                                contrast, isWhispered ? whisperFloor : accentFloor, "\(name) \(key.role)"
                            )
                            if isWhispered {
                                lowest = min(lowest, contrast)
                                if !increaseContrast {
                                    // Still a whisper: not the ink at full strength.
                                    XCTAssertLessThan(printed.alpha, 0.85, "\(name) \(key.role)")
                                }
                            }
                            functionKeys += 1
                        }
                    }

                    // The dashes: every layer the renderer made after the four a key.
                    let glyphs = try XCTUnwrap(renderer.glyphContainer.sublayers)
                    let marks = glyphs.dropFirst(drawn.count * 4).filter { !$0.isHidden }
                    XCTAssertEqual(marks.count, snapshot.layer == .letters ? 2 : 0, name)
                    for mark in marks {
                        let middle = CGPoint(x: mark.frame.midX, y: mark.frame.midY)
                        let home = try XCTUnwrap(drawn.first { $0.cap.frame.contains(middle) }, name)
                        XCTAssertTrue(["f", "j"].contains(home.key.output ?? ""), "\(name): \(home.key.label)")
                        let color = try XCTUnwrap(mark.backgroundColor, name)
                        let printed = YapThemeColor(UIColor(cgColor: color))
                        let ink = printed.opacity(printed.alpha * Double(mark.opacity))
                        // On the cap where the dash is, and where a symbol would be.
                        let under = try face(
                            of: home.cap, at: home.cap.convert(middle, from: renderer.glyphContainer)
                        )
                        for backdrop in [under, try face(of: home.cap)] {
                            let contrast = ink.compositedContrast(on: backdrop)
                            XCTAssertGreaterThanOrEqual(contrast, whisperFloor, "\(name) \(home.key.label)")
                            lowest = min(lowest, contrast)
                        }
                        dashes += 1
                    }
                }
                XCTAssertGreaterThanOrEqual(functionKeys, 20, name)
                XCTAssertEqual(dashes, 4, "\(name): F and J, on both letter layouts")
                // What Round 2 asked of Dark, with room: 3.6 and 15.5 at the least.
                if isDark {
                    XCTAssertGreaterThanOrEqual(lowest, increaseContrast ? 15.5 : 3.6, name)
                }
            }
        }
        YapKeycapSculptor.shared.purge()
    }

    // MARK: - Themes, Glass and Gestures on One Keyboard

    private func describe(_ color: CGColor?) -> String {
        guard let color else { return "none" }
        return (color.components ?? []).map { String(format: "%.3f", $0) }.joined(separator: ",")
    }

    private func describe(_ frame: CGRect) -> String {
        String(format: "%.2f,%.2f %.2fx%.2f", frame.minX, frame.minY, frame.width, frame.height)
    }

    private func describe(text layer: CATextLayer) -> String {
        guard !layer.isHidden else { return "hidden" }
        var string = layer.string as? String ?? ""
        var font = "\(layer.font.map { CTFontCopyPostScriptName($0 as! CTFont) as String } ?? "") \(layer.fontSize)"
        var ink = describe(layer.foregroundColor)
        if let attributed = layer.string as? NSAttributedString, attributed.length > 0 {
            string = attributed.string
            let attributes = attributed.attributes(at: 0, effectiveRange: nil)
            if let face = attributes[.font] as? UIFont { font = "\(face.fontName) \(face.pointSize)" }
            if let color = attributes[.foregroundColor] as? UIColor { ink = describe(color.cgColor) }
            font += " kern \(attributes[.kern] ?? 0)"
        }
        return "'\(string)' \(font) ink \(ink) opacity \(layer.opacity) at \(describe(layer.frame)) scale \(layer.contentsScale)"
    }

    /// Everything about what a renderer has drawn for `snapshot` that reaches the screen,
    /// key by key: the cap's fill or image, its corner, line and shadow, and each of its
    /// glyph layers. `extras` is what a theme adds to a few keys (numerals, marks, a lamp),
    /// those of them that are showing.
    private func drawn(
        _ renderer: YapKeycapRenderer, _ snapshot: YapKeyLayoutSnapshot
    ) throws -> [(key: YapKeySpec, look: String)] {
        let keys = snapshot.keys.filter { $0.role != .blank }
        let caps = try XCTUnwrap(renderer.capsContainer.sublayers)
        let glyphs = try XCTUnwrap(renderer.glyphContainer.sublayers)
        XCTAssertGreaterThanOrEqual(caps.count, keys.count)
        XCTAssertGreaterThanOrEqual(glyphs.count, keys.count * 4)
        var all: [(key: YapKeySpec, look: String)] = []
        for (index, key) in keys.enumerated() {
            let cap = caps[index]
            let image = cap.contents.map { "\(Unmanaged.passUnretained($0 as AnyObject).toOpaque())" } ?? "none"
            var look = "cap hidden \(cap.isHidden) at \(describe(cap.frame)) fill \(describe(cap.backgroundColor)) image \(image)"
            if cap.contents != nil {
                look += " center \(describe(cap.contentsCenter)) scale \(cap.contentsScale)"
            }
            look += " radius \(cap.cornerRadius) line \(cap.borderWidth)"
            if cap.borderWidth > 0 { look += " \(describe(cap.borderColor))" }
            look += " shadow \(cap.shadowOpacity) path \(cap.shadowPath.map { describe($0.boundingBox) } ?? "none")"
            look += " | legend \(describe(text: try XCTUnwrap(glyphs[index * 4] as? CATextLayer)))"
            look += " | letters \(describe(text: try XCTUnwrap(glyphs[index * 4 + 1] as? CATextLayer)))"
            let icon = glyphs[index * 4 + 2]
            if icon.isHidden {
                look += " | symbol hidden"
            } else {
                let mask = icon.mask?.contents.map { $0 as! CGImage }
                look += " | symbol \(mask.map { "\($0.width)x\($0.height)" } ?? "no mask") ink \(describe(icon.backgroundColor))"
                    + " opacity \(icon.opacity) at \(describe(icon.frame))"
            }
            let badge = glyphs[index * 4 + 3]
            look += badge.isHidden ? " | dot hidden" : " | dot at \(describe(badge.frame))"
            all.append((key, look))
        }
        return all
    }

    /// What a theme adds to a few keys, of the layers that are showing, in no order.
    private func extras(_ renderer: YapKeycapRenderer, _ snapshot: YapKeyLayoutSnapshot) throws -> [String] {
        let keys = snapshot.keys.filter { $0.role != .blank }
        let glyphs = try XCTUnwrap(renderer.glyphContainer.sublayers)
        return glyphs.dropFirst(keys.count * 4).filter { !$0.isHidden }.map { layer -> String in
            if let text = layer as? CATextLayer { return "numeral \(describe(text: text))" }
            return "mark \(describe(layer.backgroundColor)) at \(describe(layer.frame)) radius \(layer.cornerRadius)"
        }.sorted()
    }

    /// One renderer drew `snapshot` the long way round, another drew it from nothing:
    /// what is on screen is the same, key for key.
    private func assertSameDrawing(
        _ renderer: YapKeycapRenderer, asFresh fresh: YapKeycapRenderer, _ snapshot: YapKeyLayoutSnapshot,
        _ name: String, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let mine = try drawn(renderer, snapshot)
        let theirs = try drawn(fresh, snapshot)
        XCTAssertEqual(mine.count, theirs.count, name, file: file, line: line)
        for (a, b) in zip(mine, theirs) where a.look != b.look {
            XCTFail("\(name): \(a.key.id) is\n  \(a.look)\nand a fresh keyboard draws\n  \(b.look)", file: file, line: line)
            return
        }
        XCTAssertEqual(try extras(renderer, snapshot), try extras(fresh, snapshot), name, file: file, line: line)
        // No keycap of a layout that is gone is left showing.
        let caps = try XCTUnwrap(renderer.capsContainer.sublayers)
        XCTAssertTrue(caps.dropFirst(mine.count).allSatisfy(\.isHidden), name, file: file, line: line)
    }

    /// The glyph text layers that have been given something new to draw since they were
    /// last drawn: what a change costs in rasterized text.
    private func textLayersToDraw(_ renderer: YapKeycapRenderer) -> [CATextLayer] {
        (renderer.glyphContainer.sublayers ?? []).compactMap { $0 as? CATextLayer }.filter { $0.needsDisplay() }
    }

    private func drawText(_ renderer: YapKeycapRenderer) {
        for layer in renderer.glyphContainer.sublayers ?? [] where layer is CATextLayer {
            layer.displayIfNeeded()
        }
    }

    /// A change of theme, of its appearance or of an accessibility setting draws every key
    /// as a keyboard that came up in that look would: nothing the renderer remembers of
    /// the last look (a fill, an image, a line, a shadow, a legend, a numeral, a mark, a
    /// lamp, a font) is carried into the next. One renderer is walked through every theme
    /// in Light and Dark, the looks only Increase Contrast gives, the keyboard as it was
    /// before iOS 26 with its key shadows, and back to System Glass.
    func testAChangeOfThemeDrawsEveryKeyAsAFreshKeyboardWould() throws {
        let letters = layouts()[0]
        var looks: [(String, YapKeyboardSurfacePalette)] = []
        for theme in YapKeyboardThemeID.allCases {
            for isDark in [false, true] {
                looks.append(("\(theme.rawValue) \(isDark ? "dark" : "light")", palette(theme, isDark: isDark)))
            }
        }
        looks.append(("glass dark increased", palette(.systemGlass, isDark: true, increaseContrast: true)))
        looks.append(("blueprint light", palette(.draftsmanMono, isDark: false)))
        looks.append(("blank light increased", palette(.blank, isDark: false, increaseContrast: true)))
        looks.append(("before iOS 26", YapKeyboardSurfacePalette.resolve(
            appearance: .light, fallbackIsDark: false, overSystemBackdrop: true,
            accessibility: YapKeyboardAccessibility(), isGlassEra: false
        )))
        looks.append(("analog orange dark", palette(.bramsOrange, isDark: true)))
        looks.append(("glass light bold", YapKeyboardSurfacePalette.resolve(
            appearance: .light, fallbackIsDark: false, overSystemBackdrop: true,
            accessibility: YapKeyboardAccessibility(boldText: true), isGlassEra: true
        )))
        looks.append(("glass dark", palette(.systemGlass, isDark: true)))

        let shifts: [YapShiftState] = [.off, .manualOnce, .capsLock]
        let voices: [YapKeyboardVoicePhase] = [.ready, .listening(hold: false), .needsWake, .processing]
        let renderer = YapKeycapRenderer()
        for (index, look) in looks.enumerated() {
            // Shift, the live microphone and its dot change from one look to the next too.
            let state = state(look.1, shift: shifts[index % shifts.count], voice: voices[index % voices.count])
            renderer.render(letters, state: state)
            let fresh = YapKeycapRenderer()
            fresh.render(letters, state: state)
            try assertSameDrawing(renderer, asFresh: fresh, letters, look.0)
        }

        // And System Glass, after all of them, is the measured glass: a flat fill let
        // through at 16%, the system's corner, and no image, line or shadow on any key.
        renderer.render(letters, state: state(looks[looks.count - 1].1))
        let caps = try XCTUnwrap(renderer.capsContainer.sublayers).prefix(letters.keys.filter { $0.role != .blank }.count)
        for cap in caps {
            XCTAssertNil(cap.contents)
            XCTAssertEqual(try XCTUnwrap(cap.backgroundColor).alpha, 0.16, accuracy: 0.001)
            XCTAssertEqual(cap.cornerRadius, 8.5)
            XCTAssertEqual(cap.borderWidth, 0)
            XCTAssertEqual(cap.shadowOpacity, 0)
            XCTAssertNil(cap.shadowPath)
        }
        XCTAssertEqual(try extras(renderer, letters), [], "no numeral, mark or lamp outlives its theme")
        YapKeycapSculptor.shared.purge()
    }

    /// Shift, the microphone and Return are drawn alone, on every theme: the one key that
    /// changed (and the letters, for Shift), exactly as a full redraw would have drawn
    /// it, with no keycap image and no symbol drawn for it. And with no text rasterized
    /// that did not change: none at all for the microphone and Return, and for Shift only
    /// the letters whose case it turned, which is none of them on a theme that prints
    /// capitals whatever Shift is doing, or prints no letters.
    func testShiftTheMicrophoneAndReturnAreDrawnAloneOnEveryTheme() throws {
        let sculptor = YapKeycapSculptor.shared
        let letters = YapKeyLayoutEngine.layout(
            YapKeyLayoutRequest(availableWidth: 402, layer: .letters, showsGlobe: true, showsMic: true)
        )
        let returnOff = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(
            availableWidth: 402, layer: .letters, returnKeyEnabled: false, showsGlobe: true, showsMic: true
        ))
        let letterIDs = Set(letters.letterKeyIndices.map { letters.keys[$0].id })
        XCTAssertEqual(letterIDs.count, 26)
        let phases: [YapKeyboardVoicePhase] = [
            .connecting, .listening(hold: false), .listening(hold: true), .processing, .needsWake, .needsFullAccess
        ]

        for theme in YapKeyboardThemeID.allCases {
            for isDark in [false, true] {
                let name = "\(theme.rawValue) \(isDark ? "dark" : "light")"
                let palette = palette(theme, isDark: isDark)
                let variant = palette.theme
                sculptor.purge()
                let renderer = YapKeycapRenderer()
                renderer.render(letters, state: state(palette))
                drawText(renderer)
                XCTAssertEqual(textLayersToDraw(renderer).count, 0, name)
                let caps = sculptor.drawCount
                let symbols = renderer.symbolDrawCount
                let atRest = try drawn(renderer, letters)

                /// The keys whose drawing differs from the keyboard at rest.
                func changed(_ snapshot: YapKeyLayoutSnapshot) throws -> Set<YapKeyID> {
                    Set(try zip(drawn(renderer, snapshot), atRest).filter { $0.look != $1.look }.map(\.0.key.id))
                }

                // Shift, once: Shift's own key and the letters, and nothing else.
                var now = state(palette, shift: .manualOnce)
                renderer.updateShiftAndCase(letters, state: now)
                var fresh = YapKeycapRenderer()
                fresh.render(letters, state: now)
                try assertSameDrawing(renderer, asFresh: fresh, letters, "\(name), Shift")
                XCTAssertTrue(try changed(letters).isSubset(of: letterIDs.union([.shift])), name)
                XCTAssertTrue(try changed(letters).contains(.shift), name)
                let redrawn = textLayersToDraw(renderer)
                if variant.printsCapitals || variant.hidesLetterLegends {
                    XCTAssertEqual(redrawn.count, 0, "\(name): a legend Shift does not change was drawn again")
                    XCTAssertEqual(try changed(letters), [.shift], name)
                } else {
                    XCTAssertEqual(redrawn.count, 26, "\(name): the letters, and only the letters")
                    XCTAssertEqual(Set(redrawn.compactMap { $0.string as? String }).count, 26, name)
                    XCTAssertTrue(redrawn.allSatisfy { ($0.string as? String)?.first?.isUppercase == true }, name)
                }
                drawText(renderer)

                // Twice for Caps Lock: Shift's symbol, and no text at all.
                now = state(palette, shift: .capsLock)
                renderer.updateShiftAndCase(letters, state: now)
                fresh = YapKeycapRenderer()
                fresh.render(letters, state: now)
                try assertSameDrawing(renderer, asFresh: fresh, letters, "\(name), Caps Lock")
                XCTAssertEqual(textLayersToDraw(renderer).count, 0, "\(name): Caps Lock drew text")
                // And off again: the keyboard as it was.
                renderer.updateShiftAndCase(letters, state: state(palette))
                XCTAssertEqual(try changed(letters), [], "\(name): Shift off")
                drawText(renderer)

                // The microphone through every phase: its own key, and no text.
                for phase in phases {
                    now = state(palette, voice: phase)
                    renderer.updateKey(.mic, in: letters, state: now)
                    fresh = YapKeycapRenderer()
                    fresh.render(letters, state: now)
                    try assertSameDrawing(renderer, asFresh: fresh, letters, "\(name), \(phase)")
                    XCTAssertTrue(try changed(letters).isSubset(of: [.mic]), "\(name), \(phase)")
                    XCTAssertEqual(textLayersToDraw(renderer).count, 0, "\(name), \(phase): text was drawn")
                }
                renderer.updateKey(.mic, in: letters, state: state(palette))
                XCTAssertEqual(try changed(letters), [], "\(name): microphone at rest")

                // Return switched off by an empty field, and on again.
                renderer.updateKey(.return, in: returnOff, state: state(palette))
                fresh = YapKeycapRenderer()
                fresh.render(returnOff, state: state(palette))
                try assertSameDrawing(renderer, asFresh: fresh, returnOff, "\(name), Return off")
                XCTAssertEqual(try changed(returnOff), [.return], "\(name): Return off")
                renderer.updateKey(.return, in: letters, state: state(palette))
                XCTAssertEqual(try changed(letters), [], "\(name): Return on")
                XCTAssertEqual(textLayersToDraw(renderer).count, 0, "\(name): Return drew text")

                // Not one keycap image or symbol was drawn for any of it.
                XCTAssertEqual(sculptor.drawCount, caps, "\(name): a cap was drawn")
                XCTAssertEqual(renderer.symbolDrawCount, symbols, "\(name): a symbol was drawn")

                // A partial update asked of a renderer that was drawn for another look
                // is a full one: it never mixes two themes on one deck.
                let other = self.palette(theme == .swissGrid ? .blank : .swissGrid, isDark: !isDark)
                now = state(other, shift: .manualOnce)
                renderer.updateShiftAndCase(letters, state: now)
                fresh = YapKeycapRenderer()
                fresh.render(letters, state: now)
                try assertSameDrawing(renderer, asFresh: fresh, letters, "\(name), then another theme")
            }
        }
        sculptor.purge()
    }

    /// The control for the count of text drawn again above: a full redraw in another
    /// look does draw text, so the count tells a redraw from none.
    func testAnotherLookDoesDrawItsTextAgain() throws {
        let letters = layouts()[0]
        let renderer = YapKeycapRenderer()
        renderer.render(letters, state: state(palette(.systemGlass, isDark: true)))
        XCTAssertGreaterThanOrEqual(textLayersToDraw(renderer).count, 26, "drawn for the first time")
        drawText(renderer)
        XCTAssertEqual(textLayersToDraw(renderer).count, 0)
        // The same look again: nothing.
        renderer.render(letters, state: state(palette(.systemGlass, isDark: true)))
        XCTAssertEqual(textLayersToDraw(renderer).count, 0)
        // Light: every legend changes color.
        renderer.render(letters, state: state(palette(.systemGlass, isDark: false)))
        XCTAssertGreaterThanOrEqual(textLayersToDraw(renderer).count, 26)
    }

    private func assertSameColor(
        _ color: UIColor, _ wanted: YapThemeColor, _ name: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        let got = YapThemeColor(color)
        XCTAssertEqual(got.red, wanted.red, accuracy: 0.004, name, file: file, line: line)
        XCTAssertEqual(got.green, wanted.green, accuracy: 0.004, name, file: file, line: line)
        XCTAssertEqual(got.blue, wanted.blue, accuracy: 0.004, name, file: file, line: line)
        XCTAssertEqual(got.alpha, wanted.alpha, accuracy: 0.004, name, file: file, line: line)
    }

    /// The trail of a gliding finger is Yap's orange on System Glass, as it was measured
    /// there, and the theme's own accent on a theme, seen on its letter caps in Light and
    /// in Dark. A theme that changes under a finger changes the trail with it.
    func testTheGlideTrailWearsTheColorOfTheThemeThatIsUp() throws {
        for theme in YapKeyboardThemeID.allCases {
            for isDark in [false, true] {
                for increaseContrast in [false, true] {
                    let name = "\(theme.rawValue) \(isDark ? "dark" : "light")\(increaseContrast ? " increased" : "")"
                    let palette = palette(theme, isDark: isDark, increaseContrast: increaseContrast)
                    let trail = palette.theme.glideTrail(increaseContrast: increaseContrast)
                    assertSameColor(palette.glideTrailFill, trail, name)
                    guard theme != .systemGlass else {
                        XCTAssertEqual(palette.glideTrailFill, YapKeyboardSurfacePalette.systemGlideTrail, name)
                        continue
                    }
                    // Read where it is drawn: on the letter cap, as the palette fills it.
                    let cap = palette.theme.legendBackdrop(.alpha, increaseContrast: increaseContrast)
                    XCTAssertGreaterThanOrEqual(
                        YapThemeColor(palette.glideTrailFill).compositedContrast(on: cap),
                        increaseContrast ? 4.5 : 3.0, name
                    )
                }
            }
        }
        assertSameColor(
            YapKeyboardSurfacePalette.systemGlideTrail, YapThemeColor(YapKeyboardVoiceAccent.fill).opacity(0.72), "glass"
        )

        let points = [CGPoint(x: 40, y: 60), CGPoint(x: 90, y: 62), CGPoint(x: 140, y: 70)]
        let glass = palette(.systemGlass, isDark: true)
        let overlay = YapCalloutOverlayView(palette: glass)
        overlay.frame = CGRect(x: 0, y: 0, width: 402, height: 255)
        overlay.beginTrail(points: points, reduceMotion: false)
        let trail = try XCTUnwrap(overlay.layer.sublayers?.compactMap { $0 as? YapGlideTrailLayer }.first)
        XCTAssertNotNil(trail.path)
        XCTAssertFalse(trail.isHidden)
        assertSameColor(UIColor(cgColor: try XCTUnwrap(trail.fillColor)), YapThemeColor(0xFF6B2C, alpha: 0.72), "glass")

        // The theme changes while the finger is down.
        let orange = palette(.bramsOrange, isDark: false)
        overlay.palette = orange
        XCTAssertEqual(UIColor(cgColor: try XCTUnwrap(trail.fillColor)), orange.glideTrailFill)
        XCTAssertNotEqual(orange.glideTrailFill, glass.glideTrailFill)
        overlay.extendTrail(to: CGPoint(x: 180, y: 90))
        overlay.flushTrail()
        overlay.endTrail()

        // The next glide, on another theme again, starts in that theme's color.
        let blank = palette(.blank, isDark: true)
        overlay.palette = blank
        overlay.beginTrail(points: points, reduceMotion: true)
        XCTAssertEqual(UIColor(cgColor: try XCTUnwrap(trail.fillColor)), blank.glideTrailFill)
        overlay.cancelTrail()
        XCTAssertTrue(trail.isHidden)
        XCTAssertNil(trail.path)

        // A memory warning lets the trail go; the next one is made in the theme's color.
        overlay.purge()
        overlay.beginTrail(points: points, reduceMotion: true)
        let remade = try XCTUnwrap(overlay.layer.sublayers?.compactMap { $0 as? YapGlideTrailLayer }.first)
        XCTAssertFalse(remade === trail)
        XCTAssertEqual(UIColor(cgColor: try XCTUnwrap(remade.fillColor)), blank.glideTrailFill)
        overlay.cancelTrail()
    }

    /// "Swipe Trail Color": the trail is drawn in the color picked, one of several colors in
    /// pieces that follow the finger, and a color picked while a finger is down is on the
    /// keys at once.
    func testTheTrailWearsTheColorPickedForIt() throws {
        func resolve(_ color: YapGlideTrailColor, _ theme: YapKeyboardThemeID = .systemGlass) -> YapKeyboardSurfacePalette {
            YapKeyboardSurfacePalette.resolve(
                appearance: .dark, fallbackIsDark: true, overSystemBackdrop: true,
                accessibility: YapKeyboardAccessibility(), isGlassEra: true, theme: theme, glideTrailColor: color
            )
        }
        XCTAssertEqual(resolve(.themeAccent).glideTrailFill, YapKeyboardSurfacePalette.systemGlideTrail)
        XCTAssertNil(resolve(.themeAccent).glideTrailGradient)
        assertSameColor(resolve(.monochrome).glideTrailFill, .white, "mono on dark keys")
        assertSameColor(resolve(.custom(hex: 0x33DD66)).glideTrailFill, YapThemeColor(0x33DD66), "a custom color")
        // Only the trail changes.
        var plain = resolve(.ocean, .blank)
        XCTAssertNotNil(plain.glideTrailGradient)
        plain.glideTrailFill = resolve(.themeAccent, .blank).glideTrailFill
        plain.glideTrailGradient = nil
        XCTAssertEqual(plain.glideTrailStyle, YapGlideTrailStyle(color: .ocean))
        plain.glideTrailStyle.color = .themeAccent
        XCTAssertEqual(plain, resolve(.themeAccent, .blank))

        let points = (0..<12).map { CGPoint(x: 40 + 20 * Double($0), y: 60 + 6 * Double($0 % 3)) }
        let overlay = YapCalloutOverlayView(palette: resolve(.custom(hex: 0x33DD66)))
        overlay.frame = CGRect(x: 0, y: 0, width: 402, height: 255)
        overlay.beginTrail(points: points, reduceMotion: false)
        let trail = try XCTUnwrap(overlay.layer.sublayers?.compactMap { $0 as? YapGlideTrailLayer }.first)
        assertSameColor(UIColor(cgColor: try XCTUnwrap(trail.fillColor)), YapThemeColor(0x33DD66), "custom")
        XCTAssertTrue(trail.bands.isEmpty)

        overlay.palette = resolve(.prism)
        XCTAssertNil(trail.fillColor, "drawn in its pieces")
        let shades = Set(trail.bands.filter { $0.path != nil }.compactMap { $0.fillColor.map { UIColor(cgColor: $0) } })
        XCTAssertGreaterThan(shades.count, 2)
        XCTAssertTrue(shades.isSubset(of: Set(try XCTUnwrap(overlay.palette.glideTrailGradient).fills)))

        overlay.palette = resolve(.monochrome)
        XCTAssertTrue(trail.bands.isEmpty)
        assertSameColor(UIColor(cgColor: try XCTUnwrap(trail.fillColor)), .white, "mono")
        overlay.cancelTrail()
    }

    /// The masks the keycaps' symbols are drawn into: never more than the cache is made
    /// for, and the one that goes is the one asked for longest ago. A mask that is asked
    /// for again is never drawn again while it is held.
    func testTheSymbolCacheKeepsWhatWasJustAskedForAndNoMoreThanItsLimit() throws {
        let cache = YapKeycapSymbolCache()
        let limit = YapKeycapSymbolCache.maxEntries
        // One symbol at a size of its own each time is a mask of its own each time.
        func ask(_ size: Int) -> CGImage? {
            cache.mask(named: "shift.fill", pointSize: CGFloat(10 + size), weight: .regular, scale: 2)
        }

        var first: [CGImage] = []
        for size in 0..<limit { first.append(try XCTUnwrap(ask(size))) }
        XCTAssertEqual(cache.count, limit)
        XCTAssertEqual(cache.drawCount, limit)

        // Every one is held: asked for again, the same image and nothing drawn. The
        // order they are asked in is the order they will go in: 3 first, 0 last.
        for size in [3, 2, 1, 0] { XCTAssertTrue(try XCTUnwrap(ask(size)) === first[size]) }
        XCTAssertEqual(cache.drawCount, limit)

        // Four more than there is room for. The four oldest go, which are 4 through 7,
        // drawn after 0 through 3 and not asked for since.
        for size in limit..<(limit + 4) { XCTAssertNotNil(ask(size)) }
        XCTAssertEqual(cache.count, limit)
        XCTAssertEqual(cache.drawCount, limit + 4)
        for size in [0, 1, 2, 3] { XCTAssertTrue(try XCTUnwrap(ask(size)) === first[size], "\(size) was let go") }
        XCTAssertEqual(cache.drawCount, limit + 4, "a mask that was just asked for was drawn again")
        for size in 8..<limit { XCTAssertTrue(try XCTUnwrap(ask(size)) === first[size], "\(size) was let go") }
        XCTAssertEqual(cache.drawCount, limit + 4)

        // 4 is gone, and is drawn again when it is asked for; it takes the oldest's place.
        XCTAssertFalse(try XCTUnwrap(ask(4)) === first[4])
        XCTAssertEqual(cache.drawCount, limit + 5)
        XCTAssertEqual(cache.count, limit)

        // A symbol there is no such thing as is not kept, and nothing goes to make room.
        XCTAssertNil(cache.mask(named: "yap.no.such.symbol", pointSize: 20, weight: .regular, scale: 2))
        XCTAssertEqual(cache.count, limit)
        XCTAssertEqual(cache.drawCount, limit + 5)

        // A long session across many looks: far more masks than the limit, never more held.
        for size in 100..<400 {
            XCTAssertNotNil(ask(size))
            XCTAssertLessThanOrEqual(cache.count, limit)
        }
        XCTAssertEqual(cache.count, limit)

        // Memory is short: everything goes, and the next ask draws.
        let drawn = cache.drawCount
        cache.purge()
        XCTAssertEqual(cache.count, 0)
        XCTAssertNotNil(ask(399))
        XCTAssertEqual(cache.drawCount, drawn + 1)
        XCTAssertEqual(cache.count, 1)
    }

    /// System Glass, held to the appearance the system's glass is not in, brings a
    /// backdrop of its own and solid keys: white let through at 16% is no dark key on a
    /// light sheet. Everywhere else it is the measured glass, with thirteen themes of
    /// Yap's own beside it that are never let through.
    func testSystemGlassIsLetThroughOnlyOverGlassOfItsOwnAppearance() throws {
        func resolve(
            _ theme: YapKeyboardThemeID, field: YapKeyboardAppearanceMode, held: YapKeyboardThemeAppearance
        ) -> YapKeyboardSurfacePalette {
            YapKeyboardSurfacePalette.resolve(
                appearance: field, fallbackIsDark: field == .dark, overSystemBackdrop: true,
                accessibility: YapKeyboardAccessibility(), isGlassEra: true, theme: theme, themeAppearance: held
            )
        }
        // Following the field: the measured glass, and nothing painted behind it.
        let dark = resolve(.systemGlass, field: .dark, held: .automatic)
        XCTAssertEqual(alpha(dark.keyFill), 0.16, accuracy: 0.001)
        XCTAssertEqual(alpha(dark.keyPressedFill), 0.30, accuracy: 0.001)
        XCTAssertEqual(dark.tray, .none)
        XCTAssertEqual(dark.cornerRadius, 8.5)
        XCTAssertEqual(dark.surfaceStyle, .flatGlass)
        XCTAssertTrue(dark.usesGlassPlates)
        let light = resolve(.systemGlass, field: .light, held: .automatic)
        XCTAssertEqual(alpha(light.keyFill), 0.78, accuracy: 0.001)
        XCTAssertEqual(light.tray, .none)
        XCTAssertEqual(resolve(.systemGlass, field: .dark, held: .dark), dark, "held where the glass already is")
        XCTAssertEqual(resolve(.systemGlass, field: .light, held: .light), light)

        // Held against it: solid keys on a backdrop of the keyboard's own.
        for (field, held) in [(YapKeyboardAppearanceMode.light, YapKeyboardThemeAppearance.dark), (.dark, .light)] {
            let against = resolve(.systemGlass, field: field, held: held)
            XCTAssertEqual(against.isDark, held == .dark)
            XCTAssertEqual(alpha(against.keyFill), 1)
            XCTAssertEqual(alpha(against.keyPressedFill), 1)
            assertSameColor(against.sandboxBackdrop, try XCTUnwrap(against.tray.color), "held against the glass")
            XCTAssertFalse(against.usesGlassPlates)
            XCTAssertEqual(against.cornerRadius, 8.5)
        }

        // A theme of Yap's own is its own caps on its own tray, whatever the glass.
        for theme in YapKeyboardThemeID.allCases where !theme.isGlass {
            for field in [YapKeyboardAppearanceMode.light, .dark] {
                let themed = resolve(theme, field: field, held: .automatic)
                // The four in glass of their own show a little of the tray, and no more than that.
                let isPane = themed.surfaceStyle == .glassPane
                XCTAssertEqual(alpha(themed.keyFill), isPane ? YapKeycapGlassPane.opacity : 1, accuracy: 0.001, theme.rawValue)
                XCTAssertNotEqual(themed.tray, .none, theme.rawValue)
                XCTAssertTrue(themed.surfaceStyle.isSculpted, theme.rawValue)
                XCTAssertEqual(themed.cornerRadius, CGFloat(themed.theme.cornerRadius), theme.rawValue)
                XCTAssertFalse(themed.usesGlassPlates, theme.rawValue)
            }
        }
    }

    /// Every keycap on the deck is the measured glass: a flat fill let through as the
    /// system's own keys are, with the system's corner and no image. All but Shift while
    /// it is armed for the first capital, which is the one white key, as the system's is.
    private func assertIsMeasuredGlass(
        _ deck: YapKeyDeckSurfaceView, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let caps = keycaps(of: deck)
        XCTAssertEqual(caps.count, deck.snapshot.keys.filter { $0.role != .blank }.count, file: file, line: line)
        var glass = 0
        for cap in caps {
            XCTAssertNil(cap.contents, file: file, line: line)
            XCTAssertEqual(cap.cornerRadius, 8.5, file: file, line: line)
            XCTAssertEqual(cap.borderWidth, 0, file: file, line: line)
            XCTAssertEqual(cap.shadowOpacity, 0, file: file, line: line)
            let fill = try XCTUnwrap(cap.backgroundColor, file: file, line: line)
            if abs(fill.alpha - (deck.palette.isDark ? 0.16 : 0.78)) < 0.001 {
                glass += 1
            } else {
                XCTAssertEqual(UIColor(cgColor: fill), deck.palette.activeModifierFill, file: file, line: line)
                XCTAssertTrue(deck.session.shiftState.isUppercase, file: file, line: line)
            }
        }
        XCTAssertGreaterThanOrEqual(glass, caps.count - 1, file: file, line: line)
    }

    private func trayGradient(of surface: YapKeyboardSurfaceController) throws -> CAGradientLayer {
        let tray = try XCTUnwrap(surface.view.subviews.compactMap { $0 as? YapKeyboardTrayView }.first)
        XCTAssertEqual(tray.bounds.size, surface.view.bounds.size)
        XCTAssertFalse(tray.isUserInteractionEnabled)
        return try XCTUnwrap(tray.layer as? CAGradientLayer)
    }

    /// Phantom in the real keyboard: no letter is drawn but the one under a finger, every key
    /// still takes its touch, and all the others are drawn exactly as on Glass Blank.
    func testPhantomDrawsNoLettersUntilOneIsPressedAndGlassBlanksButtons() throws {
        save(theme: .phantomGlass, appearance: .automatic)
        let host = makeHost()
        host.layOut(width: 402)
        let surface = try XCTUnwrap(host.surface)
        let deck = surface.deck
        XCTAssertEqual(deck.palette.theme.themeID, .phantomGlass)
        XCTAssertTrue(deck.palette.hidesKeycaps)
        XCTAssertNil(try trayGradient(of: surface).colors)
        let caps = keycaps(of: deck)
        XCTAssertEqual(caps.count, deck.snapshot.keys.filter { $0.role != .blank }.count)
        func resolve(_ theme: YapKeyboardThemeID, _ accessibility: YapKeyboardAccessibility) -> YapKeyboardSurfacePalette {
            YapKeyboardSurfacePalette.resolve(
                appearance: deck.palette.isDark ? .dark : .light, fallbackIsDark: false, overSystemBackdrop: true,
                accessibility: accessibility, theme: theme
            )
        }
        for accessibility in [YapKeyboardAccessibility(), YapKeyboardAccessibility(reduceTransparency: true)] {
            // Shift on and a named Return too.
            for returnKey in [YapReturnKeyType.default, .go] {
                let snapshot = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(
                    availableWidth: 402, returnKeyType: returnKey, showsGlobe: true, showsMic: true
                ))
                let keys = snapshot.keys.filter { $0.role != .blank }
                func draw(_ theme: YapKeyboardThemeID) -> YapKeycapRenderer {
                    let renderer = YapKeycapRenderer()
                    renderer.render(snapshot, state: YapKeycapRenderState(
                        palette: resolve(theme, accessibility), shiftState: .manualOnce, isShiftHeld: false,
                        isUppercase: true, pressed: [], displayScale: 3
                    ))
                    return renderer
                }
                let (phantom, blank) = (draw(.phantomGlass), draw(.glassBlank))
                let phantomCaps = try XCTUnwrap(phantom.capsContainer.sublayers)
                let blankCaps = try XCTUnwrap(blank.capsContainer.sublayers)
                let phantomGlyphs = try XCTUnwrap(phantom.glyphContainer.sublayers)
                let blankGlyphs = try XCTUnwrap(blank.glyphContainer.sublayers)
                for (index, key) in keys.enumerated() {
                    let (cap, other) = (phantomCaps[index], blankCaps[index])
                    XCTAssertEqual(cap.frame, other.frame)
                    XCTAssertNil(cap.contents)
                    XCTAssertEqual(cap.borderWidth, 0)
                    XCTAssertEqual(cap.shadowOpacity, 0)
                    if key.role == .character {
                        XCTAssertEqual(cap.backgroundColor?.alpha ?? 0, 0, "\(key.id)")
                        continue
                    }
                    XCTAssertGreaterThan(cap.backgroundColor?.alpha ?? 0, 0.1, "\(key.id)")
                    XCTAssertEqual(cap.backgroundColor, other.backgroundColor, "\(key.id)")
                    XCTAssertEqual(cap.cornerRadius, other.cornerRadius, "\(key.id)")
                    // Its text and its icon, in place, color and strength.
                    for glyph in index * 4..<index * 4 + 4 {
                        XCTAssertEqual(phantomGlyphs[glyph].isHidden, blankGlyphs[glyph].isHidden, "\(key.id)")
                        XCTAssertEqual(phantomGlyphs[glyph].frame, blankGlyphs[glyph].frame, "\(key.id)")
                        XCTAssertEqual(phantomGlyphs[glyph].opacity, blankGlyphs[glyph].opacity, "\(key.id)")
                        XCTAssertEqual(phantomGlyphs[glyph].backgroundColor, blankGlyphs[glyph].backgroundColor, "\(key.id)")
                        XCTAssertEqual(
                            (phantomGlyphs[glyph] as? CATextLayer)?.foregroundColor,
                            (blankGlyphs[glyph] as? CATextLayer)?.foregroundColor, "\(key.id)"
                        )
                    }
                }
            }
        }
        for key in deck.snapshot.keys where key.role != .blank {
            XCTAssertTrue(deck.point(inside: CGPoint(x: key.visualFrame.midX, y: key.visualFrame.midY), with: nil))
        }

        // A press lights the glass at once; the release lets it go in one animation.
        let renderer = YapKeycapRenderer()
        renderer.render(deck.snapshot, state: YapKeycapRenderState(
            palette: deck.palette, shiftState: .off, isShiftHeld: false, isUppercase: false, pressed: [], displayScale: 3
        ))
        let index = try XCTUnwrap(deck.snapshot.keys.filter { $0.role != .blank }.firstIndex { $0.output == "t" })
        let cap = try XCTUnwrap(renderer.capsContainer.sublayers?[index])
        renderer.setPressed(true, keyID: .character("t"))
        XCTAssertGreaterThan(cap.backgroundColor?.alpha ?? 0, 0.3)
        XCTAssertNil(cap.animationKeys(), "nothing to wait for as the finger lands")
        renderer.setPressed(false, keyID: .character("t"))
        XCTAssertEqual(cap.backgroundColor?.alpha, 0)
        XCTAssertEqual(cap.animationKeys()?.count, 1)
        renderer.setPressed(true, keyID: .character("t"))
        XCTAssertNil(cap.animationKeys(), "pressed again before it had gone out")
    }

    /// What was chosen for the open space lies behind the letters of a keyboard with none on
    /// them, takes no touch, is gone on 123, and has nothing running while nothing happens.
    func testTheOpenSpaceShowsWhatWasChosenAndRestsWhenNothingHappens() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-look-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = YapSharedStore(customContainerURL: folder, enableDarwinNotifications: false)
        try store.updateKeyboardPowerPackPreferences { $0.glideTrail = .subtle }
        for theme in [YapKeyboardThemeID.glassBlank, .phantomGlass, .blank, .systemGlass] {
            for mode in YapBlankCanvasMode.allCases {
                let name = "\(theme) \(mode)"
                XCTAssertTrue(store.saveBlankCanvasStyle(YapBlankCanvasStyle(mode: mode)))
                var settings = YapKeyboardRuntimeSettings.default
                settings.themeID = theme
                let session = YapKeyboardTypingSession(bridge: YapInMemoryTextBridge(text: ""), settings: settings)
                let deck = YapKeyDeckSurfaceView(session: session, lookStore: store)
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 255))
                deck.frame = window.bounds
                window.addSubview(deck)
                window.layoutIfNeeded()
                wait { deck.palette.glideTrailStyle.shape == .hairline }
                window.layoutIfNeeded()

                guard mode != .clean, theme != .systemGlass else {
                    XCTAssertNil(deck.canvas, name)
                    deck.removeFromSuperview()
                    continue
                }
                let canvas = try XCTUnwrap(deck.canvas, name)
                XCTAssertFalse(canvas.isUserInteractionEnabled, name)
                // All of the letters, and none of the row with Space in it. Shift and Delete are
                // at the two ends of the last row of letters.
                for key in deck.snapshot.keys where ![.shift, .delete].contains(key.role) {
                    XCTAssertEqual(
                        canvas.frame.intersects(key.visualFrame), key.role == .character, "\(name) \(key.id)"
                    )
                }
                let layers = canvas.layer.sublayers ?? []
                XCTAssertFalse(layers.isEmpty, name)
                func running() -> Int { layers.reduce(0) { $0 + ($1.animationKeys()?.count ?? 0) } }
                XCTAssertEqual(running(), 0, "\(name): at rest")
                XCTAssertEqual(canvas.clockTimer != nil, mode == .minimalClock, name)
                // Behind the letters, and behind caps that can be seen through.
                let siblings = try XCTUnwrap(deck.layer.sublayers)
                XCTAssertTrue(siblings.first === canvas.layer, name)
                XCTAssertEqual(siblings[1].zPosition, theme == .blank ? -1 : 0, name)

                session.voicePhase = .listening(hold: true)
                canvas.setLevel(0.8)
                canvas.noteKeystroke(at: 1)
                let answers = (mode == .voiceWave || mode == .rhythmPulse) && !UIAccessibility.isReduceMotionEnabled
                XCTAssertEqual(running() > 0, answers, name)
                for layer in layers {
                    for key in layer.animationKeys() ?? [] {
                        XCTAssertEqual(layer.animation(forKey: key)?.repeatCount, 0, "\(name): it ends")
                    }
                }
                deck.removeFromSuperview()
                XCTAssertNil(canvas.clockTimer, name)
            }
        }
    }

    /// The quiet trails stay quiet: no glow on open glass, and as faint as their shape says.
    func testTheQuietTrailsAreDrawnFaintAndWithoutAGlow() throws {
        let points = (0..<12).map { CGPoint(x: 40 + 20 * Double($0), y: 60 + 6 * Double($0 % 3)) }
        for shape in YapGlideTrailShape.allCases {
            for color in [YapGlideTrailColor.themeAccent, .ocean] {
                let style = YapGlideTrailStyle(shape: shape, physics: .subtle)
                let overlay = YapCalloutOverlayView(palette: YapKeyboardSurfacePalette.resolve(
                    appearance: .dark, fallbackIsDark: true, overSystemBackdrop: true,
                    accessibility: YapKeyboardAccessibility(), isGlassEra: true, theme: .phantomGlass,
                    glideTrailColor: color, glideTrailStyle: style
                ))
                overlay.frame = CGRect(x: 0, y: 0, width: 402, height: 255)
                overlay.beginTrail(points: points, reduceMotion: false)
                let trail = try XCTUnwrap(overlay.layer.sublayers?.compactMap { $0 as? YapGlideTrailLayer }.first)
                XCTAssertNotNil(trail.path, shape.title)
                XCTAssertEqual(trail.opacity, Float(style.renderedOpacity), accuracy: 0.001, shape.title)
                XCTAssertEqual(trail.geometry.lifetime, style.lifetime, shape.title)
                XCTAssertEqual(trail.shadowOpacity > 0, !shape.isMinimal || shape.edgeSoftness > 0, shape.title)
                // Something is filled, by the path itself or by the pieces over it.
                let pieces = (trail.sublayers ?? []).compactMap { $0 as? CAShapeLayer }.filter { $0.path != nil }
                XCTAssertTrue(trail.fillColor != nil || !pieces.isEmpty, shape.title)
                overlay.cancelTrail()
                XCTAssertTrue((trail.sublayers ?? []).compactMap { $0 as? CAShapeLayer }.allSatisfy { $0.path == nil })
            }
        }
    }

    /// The trail is one solid shape from tail to finger, whichever way the finger goes.
    func testTheTrailHasNoHoleUnderTheFinger() throws {
        for degrees in stride(from: 0.0, to: 360, by: 30) {
            let (dx, dy) = (cos(degrees * .pi / 180), sin(degrees * .pi / 180))
            let points = (0...8).map { CGPoint(x: 100 + dx * Double($0) * 8, y: 100 + dy * Double($0) * 8) }
            let geometry = YapGlideTrailGeometry()
            for (index, point) in points.enumerated() { geometry.append(point, at: Double(index) * 0.015) }
            geometry.update(style: .default, now: 0.12)
            let path = try XCTUnwrap(YapGlideTrailLayer.path(of: geometry))
            for back in stride(from: 0.0, through: 24, by: 1) {
                let point = CGPoint(x: points[8].x - dx * back, y: points[8].y - dy * back)
                XCTAssertTrue(path.contains(point, using: .winding), "\(degrees)°, \(back) pt behind the finger")
            }
        }
    }

    /// The trail is `YapGlideTrailGeometry`'s curve, in the color picked for it on every
    /// theme, and it asks for every frame a 120 Hz screen has.
    func testTheTrailIsTheSharedGeometryInThePickedColor() throws {
        XCTAssertEqual(YapGlideTrailLayer.frameRate.preferred, 120)
        XCTAssertEqual(YapGlideTrailLayer.frameRate.maximum, 120)
        let hex = YapGlideTrailColor.custom(hex: 0x33DD66)
        let points = (0..<10).map { CGPoint(x: 40 + 22 * Double($0), y: 90 + 24 * sin(Double($0) * 0.8)) }
        for theme in YapKeyboardThemeID.allCases {
            for reduceMotion in [false, true] {
                let palette = YapKeyboardSurfacePalette.resolve(
                    appearance: .dark, fallbackIsDark: true, overSystemBackdrop: true,
                    accessibility: YapKeyboardAccessibility(), isGlassEra: true, theme: theme, glideTrailColor: hex
                )
                let overlay = YapCalloutOverlayView(palette: palette)
                overlay.frame = CGRect(x: 0, y: 0, width: 402, height: 255)
                let start = CACurrentMediaTime()
                overlay.beginTrail(points: Array(points.prefix(4)), reduceMotion: reduceMotion, at: start)
                for (index, point) in points.dropFirst(4).enumerated() {
                    overlay.extendTrail(to: point, at: start + Double(index + 1) / 240)
                }
                overlay.flushTrail()
                let trail = try XCTUnwrap(overlay.layer.sublayers?.compactMap { $0 as? YapGlideTrailLayer }.first)
                XCTAssertEqual(trail.reducesMotion, reduceMotion)
                XCTAssertEqual(UIColor(cgColor: try XCTUnwrap(trail.fillColor)), palette.glideTrailFill, theme.rawValue)
                // Between the points the touch screen gave there are more, on a curve.
                XCTAssertGreaterThan(trail.geometry.nodes.count, points.count * 2, theme.rawValue)
                XCTAssertEqual(try XCTUnwrap(trail.geometry.nodes.last).center, points[9])
                XCTAssertTrue(try XCTUnwrap(trail.path).contains(points[9], using: .winding))
                XCTAssertEqual(trail.shadowPath != nil, palette.glideTrailGlows, theme.rawValue)
                overlay.endTrail()
                XCTAssertEqual(trail.path == nil, reduceMotion, "with Reduce Motion it is gone at once")
                overlay.cancelTrail()
                XCTAssertTrue(trail.geometry.isEmpty)
            }
        }
    }

    // MARK: - Drawers

    /// A drawer takes the keys' place without the keyboard changing size, and the keys come
    /// back with it closed. Privacy Lock closes a private one on the keyboard that is up.
    func testADrawerTakesTheKeysPlaceAndPrivacyLockClosesIt() throws {
        save(.abc)
        let host = makeHost()
        host.layOut(width: 402)
        let surface = try XCTUnwrap(host.surface)
        let session = surface.session
        let height = host.askedHeight
        XCTAssertFalse(surface.deck.isHidden)
        XCTAssertFalse(session.drawers.available.contains(.notes), "not over a field that has not said what it is")
        session.hostDidChange(field: YapKeyboardFieldContext(inputTraits: UITextField(), needsInputModeSwitchKey: true))
        for drawer in YapKeyboardDrawer.allCases {
            session.drawers.hasStorage = true
            session.drawers.show(drawer)
            XCTAssertEqual(session.drawers.open, drawer)
            XCTAssertTrue(surface.deck.isHidden, drawer.rawValue)
            host.layOut(width: 402)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(host.askedHeight, height, drawer.rawValue)
            try assertFillsHost(host, width: 402, height: height)
            session.isPrivacyLocked = true
            XCTAssertEqual(session.drawers.open, drawer.isPrivate ? nil : drawer)
            XCTAssertEqual(surface.deck.isHidden, !drawer.isPrivate)
            session.isPrivacyLocked = false
            session.drawers.close()
            XCTAssertFalse(surface.deck.isHidden)
        }
        assertShowsEveryKey(surface.deck, width: 402)
        // Never in a password field or on a keypad.
        session.drawers.show(.emoji)
        session.hostDidChange(field: YapKeyboardFieldContext(traits: YapTextFieldTraits(isSecureTextEntry: true)))
        XCTAssertNil(session.drawers.open)
        XCTAssertFalse(YapKeyboardFieldContext(traits: YapTextFieldTraits(keyboardKind: .numberPad)).allowsDrawers)
        // The keyboard goes, and what it held goes with it.
        session.hostDidChange(field: YapKeyboardFieldContext())
        session.drawers.show(.clipboard)
        session.end()
        XCTAssertNil(session.drawers.open)
    }

    /// A one-time code or a card is typed on the ordinary keyboard too. What the field is
    /// for says so, and a drawer that was open goes when the cursor gets there.
    func testNoDrawerInACodeOrCardField() throws {
        save(.abc)
        let host = makeHost()
        host.layOut(width: 402)
        let session = try XCTUnwrap(host.surface).session
        session.drawers.hasStorage = true
        for type in [UITextContentType.oneTimeCode, .creditCardNumber, .username, .password] {
            let plain = UITextField()
            session.hostDidChange(field: YapKeyboardFieldContext(inputTraits: plain, needsInputModeSwitchKey: false))
            XCTAssertTrue(session.field.allowsDrawers)
            for drawer in YapKeyboardDrawer.allCases {
                session.drawers.show(drawer)
                XCTAssertEqual(session.drawers.open, drawer)
                let field = UITextField()
                field.textContentType = type
                session.hostDidChange(field: YapKeyboardFieldContext(inputTraits: field, needsInputModeSwitchKey: false))
                XCTAssertEqual(session.field.keyboardType, .default)
                XCTAssertFalse(session.field.allowsDrawers, type.rawValue)
                XCTAssertNil(session.drawers.open, "\(type.rawValue) \(drawer.rawValue)")
                session.hostDidChange(field: YapKeyboardFieldContext(inputTraits: plain, needsInputModeSwitchKey: false))
            }
        }
    }

    /// No sticker's picture outlives its drawer, Privacy Lock or a memory warning, and one
    /// that was still being read is not kept when it arrives.
    func testTheStickersPicturesAreLetGo() throws {
        save(.abc)
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        }
        try YapCustomStickerStore(store: store).addImage(picture)
        let host = makeHost()
        host.layOut(width: 402)
        let controller = host.controller
        let session = try XCTUnwrap(host.surface).session
        let (drawers, thumbnails) = (session.drawers, session.stickerThumbnails)
        func open() throws -> YapCustomSticker {
            drawers.hasStorage = true
            drawers.show(.stickers)
            wait { !drawers.stickers.isEmpty }
            let sticker = try XCTUnwrap(drawers.stickers.first)
            thumbnails.load(sticker, from: drawers)
            return sticker
        }
        let ways: [(String, () -> Void)] = [
            ("closed", { drawers.close() }),
            // `.emoji` shows recent stickers alongside recent emoji; `.kaomoji` has no stickers.
            ("another drawer", { drawers.show(.kaomoji) }),
            ("the keyboard goes", { session.end() }),
            ("Privacy Lock", { session.isPrivacyLocked = true }),
            ("a code field", {
                session.hostDidChange(field: YapKeyboardFieldContext(traits: YapTextFieldTraits(isCodeOrIdentifierField: true)))
            }),
            ("memory warning", { controller.didReceiveMemoryWarning() })
        ]
        for (name, letGo) in ways {
            let sticker = try open()
            wait { thumbnails.image(for: sticker.id) != nil }
            XCTAssertNotNil(thumbnails.image(for: sticker.id), name)
            letGo()
            XCTAssertNil(thumbnails.image(for: sticker.id), name)
            session.isPrivacyLocked = false
            session.hostDidChange(field: YapKeyboardFieldContext())
            drawers.close()

            // And with the picture still on its way.
            let again = try open()
            XCTAssertEqual(thumbnails.loading, [again.id], name)
            letGo()
            XCTAssertTrue(thumbnails.loading.isEmpty, name)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            XCTAssertNil(thumbnails.image(for: again.id), name)
            session.isPrivacyLocked = false
            session.hostDidChange(field: YapKeyboardFieldContext())
            drawers.close()
        }
        // On its own, with the drawer still up.
        let sticker = try open()
        wait { thumbnails.image(for: sticker.id) != nil }
        thumbnails.purge()
        XCTAssertNil(thumbnails.image(for: sticker.id))
    }

    /// Pictures become stickers at a size the store takes, and are only shown small.
    func testAPictureIsMadeSmallEnoughToBeASticker() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let large = UIGraphicsImageRenderer(size: CGSize(width: 1_600, height: 900), format: format).pngData { context in
            for x in stride(from: 0, to: 1_600, by: 40) {
                UIColor(hue: CGFloat(x) / 1_600, saturation: 1, brightness: 1, alpha: 1).setFill()
                context.fill(CGRect(x: x, y: 0, width: 40, height: 900))
            }
        }
        let url = storeFolder.appendingPathComponent("large.png")
        try FileManager.default.createDirectory(at: storeFolder, withIntermediateDirectories: true)
        try large.write(to: url)
        guard case .image(let data) = YapStickerImages.sticker(at: url) else { return XCTFail("not made a sticker") }
        let info = try YapCustomStickerStore.validate(image: data)
        XCTAssertEqual(info.pixelWidth, 512)
        let thumbnail = try XCTUnwrap(YapStickerImages.thumbnail(of: data, maximumPixels: 160)?.cgImage)
        XCTAssertEqual(max(thumbnail.width, thumbnail.height), 160)
    }

    /// "Blend with Bottom Dock", switched while the keyboard is up: the tray's last row of
    /// pixels goes from nothing to the theme's whole color, and back.
    func testBlendWithBottomDockChangesTheTraysBottomEdgeWhileUp() throws {
        save(theme: .nordicSlate, appearance: .automatic)
        let host = makeHost()
        host.layOut(width: 402)
        let surface = try XCTUnwrap(host.surface)
        let tray = try XCTUnwrap(surface.view.subviews.compactMap { $0 as? YapKeyboardTrayView }.first)
        func bottomAlpha() throws -> CGFloat {
            let gradient = try XCTUnwrap(tray.layer as? CAGradientLayer)
            let last = try XCTUnwrap(gradient.colors?.last)
            XCTAssertEqual(gradient.locations?.last?.doubleValue, 1)
            return (last as! CGColor).alpha
        }
        XCTAssertEqual(try bottomAlpha(), 0, accuracy: 0.001)
        var settings = surface.session.settings
        settings.blendWithBottomDock = false
        surface.session.settings = settings
        XCTAssertEqual(try bottomAlpha(), 1, accuracy: 0.001)
        settings.blendWithBottomDock = true
        surface.session.settings = settings
        XCTAssertEqual(try bottomAlpha(), 0, accuracy: 0.001)
    }

    /// Increase Contrast gives both blank glass themes an outline round every key, in Light
    /// and in Dark, and Reduce Motion takes the fade away.
    func testTheBlankGlassThemesKeepToAccessibility() throws {
        func resolve(
            _ theme: YapKeyboardThemeID, _ field: YapKeyboardAppearanceMode, _ accessibility: YapKeyboardAccessibility
        ) -> YapKeyboardSurfacePalette {
            YapKeyboardSurfacePalette.resolve(
                appearance: field, fallbackIsDark: false, overSystemBackdrop: true,
                accessibility: accessibility, isGlassEra: true, theme: theme
            )
        }
        for theme in [YapKeyboardThemeID.glassBlank, .phantomGlass] {
            for field in [YapKeyboardAppearanceMode.light, .dark] {
                let usual = resolve(theme, field, YapKeyboardAccessibility())
                XCTAssertEqual(usual.isDark, field == .dark)
                XCTAssertEqual(usual.tray, .none)
                XCTAssertGreaterThan(usual.releaseFade, 0)
                XCTAssertNil(usual.keyStroke, "no line round clear glass")
                let contrast = resolve(theme, field, YapKeyboardAccessibility(increaseContrast: true))
                let system = resolve(.systemGlass, field, YapKeyboardAccessibility(increaseContrast: true))
                XCTAssertEqual(contrast.keyStroke, try XCTUnwrap(system.keyStroke))
                XCTAssertEqual(contrast.keyStrokeWidth, 1)
                let solid = resolve(theme, field, YapKeyboardAccessibility(reduceTransparency: true))
                XCTAssertNil(solid.keyStroke, "less transparency asks for a fill, not for a line")
                XCTAssertEqual(contrast.functionLegendOpacity, 1)
                XCTAssertEqual(resolve(theme, field, YapKeyboardAccessibility(reduceMotion: true)).releaseFade, 0)
                if theme == .glassBlank {
                    XCTAssertLessThan(alpha(usual.keyFill), 0.6)
                    XCTAssertEqual(alpha(resolve(theme, field, YapKeyboardAccessibility(reduceTransparency: true)).keyFill), 1)
                }
            }
        }
    }

    /// The real controller with all three branches in it: System Glass as it was
    /// measured, at the system keyboard's height, taking the touches between its keys;
    /// the gestures on; and a theme put on while it is up changing what is drawn and
    /// nothing else.
    func testTheRealKeyboardIsGlassAndGesturesUnderAnyTheme() throws {
        save(theme: .systemGlass, appearance: .automatic)
        let host = makeHost()
        let width: CGFloat = 402
        host.layOut(width: width)
        let surface = try XCTUnwrap(host.surface)
        let deck = surface.deck
        assertShowsEveryKey(deck, width: width)

        func assertIsTheKeyboard(_ name: String, file: StaticString = #filePath, line: UInt = #line) throws {
            // The system keyboard's four rows under a bar with room in it.
            XCTAssertEqual(host.askedHeight, 255, name, file: file, line: line)
            try assertFillsHost(host, width: width, height: 255, file: file, line: line)
            // The root still takes a touch between two keycaps, under any theme.
            XCTAssertEqual(host.root.backgroundColor, YapKeyboardSurfacePalette.touchCatchingClear, name, file: file, line: line)
            XCTAssertTrue(host.root.point(inside: CGPoint(x: 60.7, y: 100), with: nil), name, file: file, line: line)
            XCTAssertTrue(deck.point(inside: CGPoint(x: 60.7, y: 100), with: nil), name, file: file, line: line)
            // Slide to Type and the Space and Delete gestures are on, as they are by default.
            XCTAssertTrue(deck.session.settings.glideTyping, name, file: file, line: line)
            XCTAssertTrue(deck.session.settings.gboardGestures, name, file: file, line: line)
            XCTAssertEqual(
                deck.session.allowsGlide, deck.session.coordinator.policy.allowsPredictions, name, file: file, line: line
            )
            // The overlay draws the trail in the palette the deck is drawn in.
            XCTAssertEqual(surface.overlay.palette, deck.palette, name, file: file, line: line)
        }

        // System Glass: the measured fills on the system's own material.
        try assertIsTheKeyboard("glass")
        XCTAssertEqual(deck.palette.surfaceStyle, .flatGlass)
        XCTAssertEqual(alpha(deck.palette.keyFill), deck.palette.isDark ? 0.16 : 0.78, accuracy: 0.001)
        XCTAssertEqual(deck.palette.cornerRadius, 8.5)
        XCTAssertEqual(surface.view.backgroundColor?.cgColor.alpha ?? 0, 0)
        XCTAssertNil(try trayGradient(of: surface).colors)
        XCTAssertEqual(deck.palette.glideTrailFill, YapKeyboardSurfacePalette.systemGlideTrail)
        try assertIsMeasuredGlass(deck)

        // Every theme of Yap's own, put on in Yap while this keyboard is up.
        for theme in YapKeyboardThemeID.allCases where !theme.isGlass {
            save(theme: theme, appearance: .dark)
            wait { deck.palette.theme.themeID == theme }
            let variant = YapKeyboardTheme.variant(theme, isDark: true)
            XCTAssertEqual(deck.palette.theme, variant, theme.rawValue)
            try assertIsTheKeyboard(theme.rawValue)
            assertShowsEveryKey(deck, width: width)
            // The tray is there, and there is nothing of it at the bottom edge, where the
            // system's strip begins.
            let shades = try XCTUnwrap(trayGradient(of: surface).colors as? [CGColor], theme.rawValue)
            XCTAssertGreaterThan(shades.map(\.alpha).max() ?? 0, 0.3, theme.rawValue)
            XCTAssertEqual(shades.last?.alpha, 0, theme.rawValue)
            XCTAssertNil(surface.view.backgroundColor, theme.rawValue)
            // Nobody chose a trail here, so it is the theme's own: its shape and its color.
            let signature = YapKeyboardTheme.signatureTrail(for: theme)
            XCTAssertEqual(deck.palette.glideTrailStyle, signature, theme.rawValue)
            let accent = variant.glideTrail(increaseContrast: false)
            let ramp = YapGlideTrailPalette(
                color: signature.color, accent: accent, cap: variant.legendBackdrop(.alpha, increaseContrast: false), isDark: true
            ).ramp
            assertSameColor(
                deck.palette.glideTrailFill, signature.color == .themeAccent ? accent : try XCTUnwrap(ramp.last), theme.rawValue
            )
            for cap in keycaps(of: deck) {
                XCTAssertNotNil(cap.contents, theme.rawValue)
                XCTAssertNil(cap.backgroundColor, theme.rawValue)
            }
        }

        // Slide to Type switched off and another theme chosen in one save: both arrive.
        var preferences = YapKeyboardPreferences.default
        preferences.defaultDeckMode = .abc
        preferences.themeID = .porcelainSculpt
        preferences.themeAppearance = .light
        preferences.glideTyping = false
        preferences.gboardGestures = false
        XCTAssertTrue(store.saveKeyboardPreferences(preferences))
        wait { deck.palette.theme.themeID == .porcelainSculpt && !deck.session.settings.glideTyping }
        XCTAssertEqual(deck.palette.theme, YapKeyboardTheme.variant(.porcelainSculpt, isDark: false))
        XCTAssertFalse(deck.session.settings.glideTyping)
        XCTAssertFalse(deck.session.settings.gboardGestures)
        XCTAssertFalse(deck.session.allowsGlide)
        XCTAssertEqual(host.askedHeight, 255)

        // Three themes saved one after another: the keyboard ends on the last, and an
        // older read that was still on its way never puts an earlier one back.
        save(theme: .blank, appearance: .dark)
        save(theme: .swissGrid, appearance: .light)
        save(theme: .systemGlass, appearance: .automatic)
        wait { deck.palette.theme.themeID == .systemGlass }
        let settle = Date().addingTimeInterval(0.4)
        while Date() < settle {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(deck.palette.theme.themeID, .systemGlass)
        XCTAssertEqual(deck.session.settings.themeID, .systemGlass)
        XCTAssertEqual(deck.session.settings.themeAppearance, .automatic)
        XCTAssertTrue(deck.session.settings.glideTyping, "and the gestures the last save left on")
        try assertIsTheKeyboard("glass again")
        XCTAssertEqual(alpha(deck.palette.keyFill), deck.palette.isDark ? 0.16 : 0.78, accuracy: 0.001)
        XCTAssertEqual(surface.view.backgroundColor?.cgColor.alpha ?? 0, 0)
        try assertIsMeasuredGlass(deck)
        YapKeycapSculptor.shared.purge()
    }

    // MARK: - A Layer With a Transform

    /// A layer that is scaled keeps the host's size as its own and stays in the middle.
    ///
    /// Sized by its frame, it would be given bounds twice the host's to make a box of the
    /// host's size once halved, and the letters would be laid out for 804 pt.
    func testALayerWithATransformIsStillTheHostsSize() throws {
        save(.abc)
        let host = makeHost()
        let surface = try XCTUnwrap(host.surface)
        let chrome = try XCTUnwrap(host.chrome)
        let half = CGAffineTransform(scaleX: 0.5, y: 0.5)
        let layers: [UIView] = [chrome, surface.deck, surface.overlay]
        for layer in layers {
            layer.transform = half
        }

        for width in Self.widths {
            host.layOut(width: width)
            let height = YapKeyLayoutEngine.preferredHeight(availableWidth: width, isCompactLandscape: false)
            let size = CGSize(width: width, height: height)
            XCTAssertEqual(surface.view.bounds.size, size, "\(width)")
            for layer in layers {
                XCTAssertEqual(layer.bounds.size, size, "\(width) \(type(of: layer))")
                XCTAssertEqual(layer.center, CGPoint(x: width / 2, y: height / 2), "\(width) \(type(of: layer))")
                XCTAssertEqual(layer.transform, half)
            }
            // The letters are laid out for the width the keyboard has.
            XCTAssertEqual(surface.deck.snapshot.size, size, "\(width)")
            XCTAssertEqual(surface.deck.snapshot.rows.map(\.count), [10, 9, 9, 4], "\(width)")
        }

        // Back at the identity each is the host's bounds again, with nothing left over.
        for layer in layers {
            layer.transform = .identity
        }
        host.layOut(width: 402)
        let height = YapKeyLayoutEngine.preferredHeight(availableWidth: 402, isCompactLandscape: false)
        try assertFillsHost(host, width: 402, height: height)
        assertShowsEveryKey(surface.deck, width: 402)
    }

    // MARK: - Fields That Do Not Say What They Are

    /// A dictation is timed only in a field that says it is not a private one. A field that
    /// leaves out a trait that would tell counts as private, whatever a plain field has there.
    func testAFieldThatDoesNotSayWhatItIsCountsAsPrivate() throws {
        let controller = makeHost().controller
        let viewModel = try XCTUnwrap(
            Mirror(reflecting: controller).children.first { $0.label == "viewModel" }?.value as? KeyboardExtensionViewModel
        )
        // Nobody can ask before the keyboard is about to appear, and nothing is timed until then.
        XCTAssertNil(viewModel.isSensitiveField)
        XCTAssertNil(viewModel.currentFieldExtent)
        controller.viewWillAppear(false)
        defer { controller.viewWillDisappear(false) }
        XCTAssertNotNil(viewModel.currentFieldExtent)
        let isPrivate = try XCTUnwrap(viewModel.isSensitiveField)
        // The system's own proxy says all of it. If it did not, nothing would ever be timed.
        XCTAssertFalse(isPrivate())

        let getter = try XCTUnwrap(
            class_getInstanceMethod(UIInputViewController.self, #selector(getter: UIInputViewController.textDocumentProxy))
        )
        var proxy: SilentProxy = SilentProxy()
        let answer: @convention(block) (AnyObject) -> AnyObject = { _ in proxy }
        let original = method_setImplementation(getter, imp_implementationWithBlock(answer))
        defer { method_setImplementation(getter, original) }

        XCTAssertTrue(isPrivate(), "Says nothing")
        for left in SilentProxy.telling {
            proxy = SilentProxy(leavingOut: left)
            XCTAssertTrue(isPrivate(), "Leaves out \(left)")
        }
        proxy = SilentProxy(leavingOut: nil)
        XCTAssertFalse(isPrivate(), "Says it is a plain field")
        proxy.isSecureTextEntry = true
        XCTAssertTrue(isPrivate(), "Says it is a password")
    }

    private static let ordinaryTraits = YapTextTraitsFingerprint(
        keyboardType: 0, returnKeyType: 0, autocapitalizationType: 2, sensitivity: .ordinary
    )

    /// Dictates and presses Send on the keyboard's own view model, with `change` made before one
    /// of its steps, and returns how many sends are on record then.
    private func recordedSends(at step: Int = 0, _ change: (_ settings: URL) throws -> Void) throws -> Int {
        let id = UUID().uuidString
        let folder = storeFolder.appendingPathComponent(id, isDirectory: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        defer { UserDefaults.standard.removePersistentDomain(forName: id) }
        let store = YapSharedStore(
            customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)
        store.saveSettings(YapSettings(privacyLockEnabled: false))
        store.writeBridgeHeartbeat(warmUntil: Date().addingTimeInterval(600))
        // The file alone says it, so that a test has one copy to change.
        defaults.removeObject(forKey: "yap.shared.settings.v1")
        let settings = folder.appendingPathComponent("yap.shared.settings.v1.json")
        let good = try Data(contentsOf: settings)

        let viewModel = KeyboardExtensionViewModel(store: store, diagnostics: YapDiagnosticLog(directory: folder))
        let anchor = YapDocumentAnchor(documentID: UUID(), contextBeforeInput: "", traits: Self.ordinaryTraits)
        viewModel.hasFullAccess = true
        viewModel.isSensitiveField = { false }
        viewModel.fieldSensitivity = { .ordinary }
        viewModel.currentAnchor = { anchor }
        viewModel.currentDocumentID = { anchor.documentID }
        viewModel.insertText = { _ in true }
        viewModel.keyboardWillAppear()
        viewModel.keyboardDidAppear()
        defer { viewModel.keyboardDidDisappear() }

        let steps: [() throws -> Void] = [
            { viewModel.voiceTapped() },
            {
                let request = try XCTUnwrap(store.loadPendingKeyboardRequest(), "It did not start")
                store.saveKeyboardSession(YapKeyboardSessionState(
                    status: .completed, finalText: "on my way", finalTextId: UUID(), requestId: request.id
                ))
                viewModel.refreshSession()
                XCTAssertEqual(viewModel.lastResult, "on my way", "It did not land")
            },
            { viewModel.willInsertForSend("\n", returnKeyType: .send) },
        ]
        for (index, run) in steps.enumerated() {
            if index == step { try change(settings) }
            try run()
            // As they were for the steps that follow. The last is still being saved.
            if index == step, index < 2 { try good.write(to: settings) }
        }
        let sends = YapDictationSendLatencyStore(store: store)
        wait { !sends.load().isEmpty }
        return sends.load().count
    }

    /// Privacy Lock has to be known to be off when a dictation starts, when it lands and when
    /// it is sent. Settings that cannot be read used to count as unlocked ones.
    func testASendIsRecordedOnlyWhilePrivacyLockIsKnownToBeOff() throws {
        XCTAssertEqual(try recordedSends { _ in }, 1, "Off")
        let changes: [(String, (URL) throws -> Void)] = [
            ("on", { url in
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                try encoder.encode(YapSettings(privacyLockEnabled: true)).write(to: url)
            }),
            ("damaged", { try Data(#"{"privacyLockEnabled":true,"macCompanionPort":"x"}"#.utf8).write(to: $0) }),
            ("gone", { try FileManager.default.removeItem(at: $0) }),
        ]
        for (name, change) in changes {
            for step in 0..<3 {
                XCTAssertEqual(try recordedSends(at: step, change), 0, "\(name), step \(step)")
            }
        }
    }

    // MARK: - Waiting for the Text, and After

    /// A keyboard in one app, with a field that says what it is, on a store it may share with the
    /// keyboard in another.
    @MainActor
    private final class Desk {
        let viewModel: KeyboardExtensionViewModel
        let store: YapSharedStore
        var field: YapDocumentAnchor
        var inserted: [String] = []

        init(store: YapSharedStore, context: String = "See you at") {
            self.store = store
            field = YapDocumentAnchor(
                documentID: UUID(), contextBeforeInput: context, traits: YapKeyboardHostedLayoutTests.ordinaryTraits)
            viewModel = KeyboardExtensionViewModel(
                store: store, diagnostics: YapDiagnosticLog(directory: store.containerURL))
            viewModel.hasFullAccess = true
            viewModel.isSensitiveField = { false }
            viewModel.fieldSensitivity = { .ordinary }
            viewModel.currentAnchor = { [unowned self] in self.field }
            viewModel.currentDocumentID = { [unowned self] in self.field.documentID }
            viewModel.insertText = { [unowned self] in self.inserted.append($0); return true }
        }

        /// Asks for a dictation and has Yap listen to it. Returns its request.
        func dictate() throws -> UUID {
            viewModel.voiceTapped()
            let request = try XCTUnwrap(store.loadPendingKeyboardRequest(), "It did not start")
            say(.listening, request.id, partial: "on my")
            XCTAssertTrue(viewModel.phase.isListening)
            return request.id
        }

        func done() {
            viewModel.voiceTapped()
            XCTAssertEqual(viewModel.phase, .processing)
        }

        /// What Yap says about the dictation. Nothing is posted between processes here.
        func say(_ status: YapKeyboardSessionStatus, _ request: UUID, partial: String = "", text: String? = nil) {
            store.saveKeyboardSession(YapKeyboardSessionState(
                status: status, partialText: partial, finalText: text, finalTextId: text.map { _ in UUID() },
                requestId: request))
            viewModel.refreshSession()
        }
    }

    private func sharedStore(privacyLocked: Bool = false) throws -> YapSharedStore {
        let id = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: id) }
        let store = YapSharedStore(
            customContainerURL: storeFolder.appendingPathComponent(id, isDirectory: true), customDefaults: defaults,
            enableDarwinNotifications: false)
        store.saveSettings(YapSettings(privacyLockEnabled: privacyLocked))
        store.writeBridgeHeartbeat(warmUntil: Date().addingTimeInterval(600))
        return store
    }

    private func appear(_ desk: Desk) {
        desk.viewModel.keyboardWillAppear()
        desk.viewModel.keyboardDidAppear()
        wait { desk.viewModel.knowsPrivacyLock }
        XCTAssertTrue(desk.viewModel.knowsPrivacyLock)
    }

    func testTheKeyboardWaitsPastTwelveSecondsWhileYapIsAtWork() throws {
        let desk = Desk(store: try sharedStore())
        appear(desk)
        let request = try desk.dictate()
        desk.done()
        desk.say(.processing, request)
        let asked = try XCTUnwrap(desk.viewModel.finishAskedAt)
        func look(after seconds: Double, heardOf: Double?) -> TimeInterval? {
            let now = asked.addingTimeInterval(seconds)
            if let heardOf {
                desk.store.saveKeyboardProgress(YapKeyboardProgress(
                    requestId: request, stage: .mac, audioSeconds: 90, stampedAt: now.addingTimeInterval(-heardOf)))
            }
            return desk.viewModel.lookAtFinish(of: request, now: now)
        }
        for seconds in stride(from: 12.0, through: 24, by: 2) {
            XCTAssertNotNil(look(after: seconds, heardOf: 1), "\(seconds) seconds")
            XCTAssertEqual(desk.viewModel.phase, .processing, "\(seconds) seconds")
            XCTAssertNil(desk.viewModel.note)
        }
        // And there it is: typed where it was asked for.
        desk.say(.completed, request, text: "on my way")
        XCTAssertEqual(desk.inserted, ["on my way "])
        XCTAssertNil(desk.store.loadPendingKeyboardRequest())
        desk.viewModel.keyboardDidDisappear()
    }

    func testAYapThatHasGoneQuietIsNotWaitedForForEver() throws {
        for (what, quiet, waited, note) in [
            ("never said a word", nil, 12.0, "Yap didn't answer"),
            ("stopped saying so", 9.0, 14.0, "Yap didn't answer"),
            ("said one thing at once", 8.0, 9.0, "Yap didn't answer"),
            ("says so for ever", 1.0, 25.0, "Still working on it"),
        ] as [(String, Double?, Double, String)] {
            let desk = Desk(store: try sharedStore())
            appear(desk)
            let request = try desk.dictate()
            desk.done()
            let now = try XCTUnwrap(desk.viewModel.finishAskedAt).addingTimeInterval(waited)
            if let quiet {
                desk.store.saveKeyboardProgress(YapKeyboardProgress(
                    requestId: request, stage: .local, audioSeconds: 90, stampedAt: now.addingTimeInterval(-quiet)))
            }
            XCTAssertNil(desk.viewModel.lookAtFinish(of: request, now: now), what)
            XCTAssertFalse(desk.viewModel.phase.isBusy, what)
            XCTAssertEqual(desk.viewModel.note, note, what)
            desk.viewModel.keyboardDidDisappear()
        }
    }

    /// The keyboard gives up on a dictation, as it did on a long one that was a second away.
    private func giveUp(_ desk: Desk, on request: UUID) throws {
        desk.done()
        XCTAssertNil(desk.viewModel.lookAtFinish(
            of: request, now: try XCTUnwrap(desk.viewModel.finishAskedAt).addingTimeInterval(12)))
        XCTAssertFalse(desk.viewModel.phase.isBusy)
        XCTAssertNil(desk.viewModel.pendingText)
        XCTAssertEqual(desk.store.loadPendingKeyboardRequest()?.id, request, "it is still looked out for")
    }

    func testTextThatComesAfterTheKeyboardGaveUpIsStillOffered() throws {
        // The user has begun to write it by hand: behind Insert, one tap away.
        var desk = Desk(store: try sharedStore())
        appear(desk)
        var request = try desk.dictate()
        try giveUp(desk, on: request)
        desk.field = YapDocumentAnchor(
            documentID: desk.field.documentID.flatMap(UUID.init(uuidString:)), contextBeforeInput: "See you at sev",
            traits: Self.ordinaryTraits)
        desk.say(.completed, request, text: "seven tonight")
        XCTAssertEqual(desk.inserted, [])
        XCTAssertEqual(desk.viewModel.pendingText, "seven tonight")
        XCTAssertNil(desk.store.loadPendingKeyboardRequest())
        // Once: Yap saying it again changes nothing.
        desk.viewModel.insertPending()
        XCTAssertEqual(desk.inserted, ["seven tonight "])
        desk.viewModel.refreshSession()
        XCTAssertNil(desk.viewModel.pendingText)
        XCTAssertEqual(desk.inserted.count, 1)
        desk.viewModel.keyboardDidDisappear()

        // Nothing at all has changed in the field: it goes in, with Undo in front.
        desk = Desk(store: try sharedStore())
        appear(desk)
        request = try desk.dictate()
        try giveUp(desk, on: request)
        desk.say(.completed, request, text: "seven tonight")
        XCTAssertEqual(desk.inserted, ["seven tonight "])
        XCTAssertTrue(desk.viewModel.offersUndoFirst)
        desk.viewModel.keyboardDidDisappear()

        // The same with Privacy Lock on: neither by itself nor behind Insert.
        desk = Desk(store: try sharedStore(privacyLocked: true))
        appear(desk)
        request = try desk.dictate()
        try giveUp(desk, on: request)
        desk.say(.completed, request, text: "seven tonight")
        XCTAssertEqual(desk.inserted, [])
        XCTAssertNil(desk.viewModel.pendingText)
        XCTAssertNil(desk.store.loadPendingKeyboardRequest(), "nor is it looked out for")
        desk.viewModel.keyboardDidDisappear()

        // Yap heard nothing after all, and says no more about it.
        desk = Desk(store: try sharedStore())
        appear(desk)
        request = try desk.dictate()
        try giveUp(desk, on: request)
        desk.say(.idle, request)
        XCTAssertNil(desk.store.loadPendingKeyboardRequest())
        XCTAssertNil(desk.viewModel.pendingText)
        desk.viewModel.keyboardDidDisappear()
    }

    /// Yap has saved the lock, and the keyboard has not heard of it: nothing is posted between
    /// processes here, so what it last read still says that it is off.
    private func lockUnheard(_ desk: Desk) {
        XCTAssertTrue(desk.store.saveSettings(YapSettings(privacyLockEnabled: true)))
        XCTAssertFalse(desk.viewModel.settings.privacyLockEnabled)
    }

    func testALockTheKeyboardHasNotHeardOfKeepsLateTextOut() throws {
        let desk = Desk(store: try sharedStore())
        appear(desk)
        let request = try desk.dictate()
        try giveUp(desk, on: request)
        lockUnheard(desk)
        // Nothing has changed in the field: without the lock it would go in.
        desk.say(.completed, request, text: "seven tonight")
        XCTAssertEqual(desk.inserted, [])
        XCTAssertNil(desk.viewModel.pendingText)
        XCTAssertNil(desk.store.loadPendingKeyboardRequest())
        // Off again: it does not come back.
        XCTAssertTrue(desk.store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        desk.viewModel.reloadSettings()
        desk.viewModel.refreshSession()
        desk.viewModel.insertPending()
        XCTAssertEqual(desk.inserted, [])
        XCTAssertNil(desk.viewModel.pendingText)
        desk.viewModel.keyboardDidDisappear()
    }

    func testPrivacyLockTakesWhatWaitsAndWhatIsStillToCome() throws {
        let ends: [(String, (Desk) -> Void)] = [
            ("Insert, before the keyboard has heard", { $0.viewModel.insertPending() }),
            ("Yap says so", { $0.viewModel.reloadSettings() }),
            ("set here", { $0.viewModel.settings.privacyLockEnabled = true }),
            // Before the first frame, and not when the settings have been read.
            ("back on screen", { $0.viewModel.keyboardDidDisappear(); $0.viewModel.keyboardWillAppear() }),
        ]
        for (what, end) in ends {
            // One that is offered already.
            var desk = Desk(store: try sharedStore())
            appear(desk)
            var request = try desk.dictate()
            desk.field = Desk(store: desk.store).field
            desk.say(.completed, request, text: "seven tonight")
            XCTAssertEqual(desk.viewModel.pendingText, "seven tonight", what)
            lockUnheard(desk)
            end(desk)
            XCTAssertNil(desk.viewModel.pendingText, what)
            desk.viewModel.insertPending()
            XCTAssertEqual(desk.inserted, [], what)
            desk.viewModel.keyboardDidDisappear()

            // One that is still to come.
            guard !what.hasPrefix("Insert") else { continue }
            desk = Desk(store: try sharedStore())
            appear(desk)
            request = try desk.dictate()
            try giveUp(desk, on: request)
            lockUnheard(desk)
            end(desk)
            XCTAssertNil(desk.store.loadPendingKeyboardRequest(), what)
            XCTAssertTrue(desk.store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
            appear(desk)
            desk.say(.completed, request, text: "seven tonight")
            XCTAssertNil(desk.viewModel.pendingText, what)
            XCTAssertEqual(desk.inserted, [], what)
            desk.viewModel.keyboardDidDisappear()
        }
    }

    func testAFieldWithoutANameIsNotTypedInOnceTheKeyboardWasAway() throws {
        let draft = "A message that is long enough "
        func unnamed() -> YapDocumentAnchor {
            YapDocumentAnchor(documentID: nil, contextBeforeInput: draft, traits: Self.ordinaryTraits)
        }
        // It stayed on screen, and it is not late: as ever.
        var desk = Desk(store: try sharedStore())
        desk.field = unnamed()
        appear(desk)
        desk.say(.completed, try desk.dictate(), text: "seven tonight")
        XCTAssertEqual(desk.inserted, ["seven tonight "])
        desk.viewModel.keyboardDidDisappear()

        // Late: offered.
        desk = Desk(store: try sharedStore())
        desk.field = unnamed()
        appear(desk)
        var request = try desk.dictate()
        try giveUp(desk, on: request)
        desk.say(.completed, request, text: "seven tonight")
        XCTAssertEqual(desk.inserted, [])
        XCTAssertEqual(desk.viewModel.pendingText, "seven tonight")
        desk.viewModel.keyboardDidDisappear()

        // In time, and the keyboard was away: the same one, and the one in another app, where the
        // same draft is in a field that has no name either.
        for isAnotherApp in [false, true] {
            let first = Desk(store: try sharedStore())
            first.field = unnamed()
            appear(first)
            request = try first.dictate()
            first.viewModel.keyboardDidDisappear()
            let next = isAnotherApp ? Desk(store: first.store) : first
            next.field = unnamed()
            appear(next)
            next.say(.completed, request, text: "seven tonight")
            XCTAssertEqual(next.inserted, [], "another app \(isAnotherApp)")
            XCTAssertEqual(next.viewModel.pendingText, "seven tonight", "another app \(isAnotherApp)")
            next.viewModel.insertPending()
            XCTAssertEqual(next.inserted, ["seven tonight "])
            next.viewModel.keyboardDidDisappear()
        }
    }

    func testLateTextIsOfferedByAKeyboardThatWasClosedMeanwhile() throws {
        let store = try sharedStore()
        let desk = Desk(store: store)
        appear(desk)
        let request = try desk.dictate()
        try giveUp(desk, on: request)
        desk.viewModel.keyboardDidDisappear()
        store.saveKeyboardSession(YapKeyboardSessionState(
            status: .completed, finalText: "seven tonight", finalTextId: UUID(), requestId: request))

        // Its process is gone, and the keyboard comes up again somewhere else.
        let next = Desk(store: store, context: "Another chat altogether ")
        appear(next)
        XCTAssertEqual(next.viewModel.pendingText, "seven tonight")
        XCTAssertEqual(next.inserted, [])
        XCTAssertNil(store.loadPendingKeyboardRequest())
        next.viewModel.keyboardDidDisappear()

        // The first one, back on screen, does not put it in a second time.
        appear(desk)
        XCTAssertEqual(desk.inserted, [])
        XCTAssertNil(desk.viewModel.pendingText)
        desk.viewModel.keyboardDidDisappear()
    }

    func testLateTextIsNotPutBesideTheWordsThatAreInTheFieldAlready() throws {
        for (final, offered) in [
            ("On my way.", nil), ("On my way home.", "home."), ("Oh, my weigh-in.", "Oh, my weigh-in."),
        ] as [(String, String?)] {
            let desk = Desk(store: try sharedStore())
            var isInked = false
            desk.viewModel.stageInk = { _ in isInked = true; return true }
            desk.viewModel.leaveInk = { [unowned desk] in
                guard isInked else { return }
                isInked = false
                desk.viewModel.inkWasLeft("on my way")
            }
            appear(desk)
            let request = try desk.dictate()
            XCTAssertTrue(isInked)
            try giveUp(desk, on: request)
            XCTAssertFalse(isInked, "what the user has seen stays")
            desk.say(.completed, request, text: final)
            XCTAssertEqual(desk.viewModel.pendingText, offered, final)
            XCTAssertEqual(desk.inserted, [], final)
            desk.viewModel.keyboardDidDisappear()
        }
    }

    func testANewDictationDoesNotCutOffTheOneYapIsStillReading() throws {
        let desk = Desk(store: try sharedStore())
        appear(desk)
        let request = try desk.dictate()
        try giveUp(desk, on: request)
        _ = desk.store.consumePendingKeyboardCommand()
        desk.store.saveKeyboardProgress(YapKeyboardProgress(requestId: request, stage: .local, audioSeconds: 90))
        desk.viewModel.voiceTapped()
        XCTAssertNil(desk.store.consumePendingKeyboardCommand(), "Yap was not asked to listen")
        XCTAssertEqual(desk.viewModel.note, "Still working on the last one")
        // Yap is done with it, or gone: a new one starts, and nothing is looked out for any more.
        desk.store.clearKeyboardProgress()
        desk.viewModel.voiceTapped()
        XCTAssertEqual(desk.store.consumePendingKeyboardCommand()?.action, .startDictation)
        let next = try XCTUnwrap(desk.store.loadPendingKeyboardRequest())
        XCTAssertNotEqual(next.id, request)
        XCTAssertNil(next.gaveUpAt)
        desk.viewModel.keyboardDidDisappear()
    }

    func testADictationGoesOnInTheAppTheUserSwitchedTo() throws {
        let store = try sharedStore()
        let chat = Desk(store: store, context: "A message that is long enough ")
        appear(chat)
        let request = try chat.dictate()
        _ = store.consumePendingKeyboardCommand()

        // To another app, still talking. The keyboard there shows it, and nothing was stopped.
        chat.viewModel.keyboardDidDisappear()
        XCTAssertNil(store.consumePendingKeyboardCommand(), "the microphone stays open")
        let mail = Desk(store: store, context: "Dear Maya, ")
        appear(mail)
        XCTAssertTrue(mail.viewModel.phase.isListening)
        mail.say(.listening, request, partial: "on my way")
        XCTAssertEqual(mail.viewModel.liveText, "on my way")

        // Done, there.
        mail.done()
        let command = try XCTUnwrap(store.consumePendingKeyboardCommand())
        XCTAssertEqual(command.action, .stopDictation)
        XCTAssertEqual(command.requestId, request)
        XCTAssertEqual(store.loadPendingKeyboardRequest()?.anchorLoss, .fieldChanged)
        mail.say(.completed, request, text: "on my way")
        XCTAssertEqual(mail.inserted, [], "it was asked for in another app")
        XCTAssertEqual(mail.viewModel.pendingText, "on my way")
        mail.viewModel.insertPending()
        XCTAssertEqual(mail.inserted, ["on my way "])
        mail.viewModel.keyboardDidDisappear()

        // Back in the first app, whose keyboard was only away: it is not typed there as well.
        appear(chat)
        XCTAssertEqual(chat.inserted, [])
        XCTAssertNil(chat.viewModel.pendingText)
        XCTAssertFalse(chat.viewModel.phase.isBusy)
        chat.viewModel.keyboardDidDisappear()
    }

    func testADictationBegunInYapIsFinishedOnTheKeyboard() throws {
        // What Yap leaves as it goes to the background in the middle of one.
        let store = try sharedStore()
        var request = YapKeyboardPendingRequest()
        request.anchorLoss = .startedInYap
        store.savePendingKeyboardRequest(request)
        store.saveKeyboardSession(YapKeyboardSessionState(
            status: .listening, partialText: "on my", requestId: request.id))
        let desk = Desk(store: store)
        appear(desk)
        XCTAssertTrue(desk.viewModel.phase.isListening)
        desk.done()
        XCTAssertEqual(store.consumePendingKeyboardCommand()?.action, .stopDictation)
        desk.say(.processing, request.id)
        desk.say(.completed, request.id, text: "on my way")
        XCTAssertEqual(desk.inserted, [], "nobody said it goes here")
        XCTAssertEqual(desk.viewModel.pendingText, "on my way")
        desk.viewModel.keyboardDidDisappear()
    }

    func testADictationThatEndedByItselfIsWatchedToo() throws {
        let desk = Desk(store: try sharedStore())
        appear(desk)
        let request = try desk.dictate()
        XCTAssertNil(desk.viewModel.finishAskedAt)
        desk.say(.processing, request)
        let asked = try XCTUnwrap(desk.viewModel.finishAskedAt, "nobody pressed Done, and Yap may still go")
        XCTAssertNil(desk.viewModel.lookAtFinish(of: request, now: asked.addingTimeInterval(12)))
        XCTAssertFalse(desk.viewModel.phase.isBusy)
        desk.viewModel.keyboardDidDisappear()
    }

    // MARK: - Silent Lip-Reading

    /// The keyboard sends the user to Yap to read their lips, and the sentence chosen there
    /// comes back as a dictation does: straight into the field it was asked for in, never by
    /// itself into another, and with nothing left waiting when none was chosen.
    func testALipReadSentenceComesBackToTheFieldItWasAskedForIn() throws {
        func field(_ context: String) -> YapDocumentAnchor {
            YapDocumentAnchor(documentID: UUID(), contextBeforeInput: context, traits: Self.ordinaryTraits)
        }
        let id = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        defer { UserDefaults.standard.removePersistentDomain(forName: id) }
        let store = YapSharedStore(
            customContainerURL: storeFolder.appendingPathComponent(id, isDirectory: true), customDefaults: defaults,
            enableDarwinNotifications: false
        )
        // As Yap does when it is first opened: nothing is offered until the lock is said to be off.
        XCTAssertTrue(store.saveSettingsOnNewInstall())
        let viewModel = KeyboardExtensionViewModel(store: store, diagnostics: YapDiagnosticLog(directory: store.containerURL))
        var current = field("A message that is long enough ")
        var inserted: [String] = []
        var opened: [URL] = []
        var opens = true
        viewModel.currentAnchor = { current }
        viewModel.currentDocumentID = { current.documentID }
        viewModel.isSensitiveField = { false }
        viewModel.fieldSensitivity = { .ordinary }
        viewModel.insertText = { inserted.append($0); return true }
        viewModel.openHostApp = { url, completion in
            opened.append(url)
            completion(opens)
        }
        func appear() {
            viewModel.keyboardWillAppear()
            viewModel.keyboardDidAppear()
            // Nothing is placed before the settings were read again.
            wait { viewModel.knowsPrivacyLock }
        }
        /// The tile, and the request Yap is opened with.
        func ask() throws -> UUID {
            viewModel.openLipReading()
            let link = try XCTUnwrap(YapLipReadLink.request(from: try XCTUnwrap(opened.last)))
            XCTAssertTrue(link.isFromKeyboard)
            XCTAssertEqual(store.loadPendingKeyboardRequest()?.id, link.requestID)
            viewModel.keyboardDidDisappear()
            return try XCTUnwrap(link.requestID)
        }

        // Without Full Access there is no store to meet Yap in.
        viewModel.hasFullAccess = false
        viewModel.openLipReading()
        XCTAssertEqual(opened, [])
        viewModel.hasFullAccess = true
        appear()

        // Back in the same field: it goes in.
        XCTAssertNotNil(store.stageLipReadText("On my way", requestID: try ask()))
        appear()
        XCTAssertEqual(inserted, ["On my way "])
        XCTAssertNil(viewModel.pendingText)
        XCTAssertNil(store.loadPendingKeyboardRequest())

        // Back in another one: it asks first.
        XCTAssertNotNil(store.stageLipReadText("Call me later", requestID: try ask()))
        current = field("Somebody else's conversation ")
        appear()
        XCTAssertEqual(inserted.count, 1)
        XCTAssertEqual(viewModel.pendingText, "Call me later")
        viewModel.discardPending()
        XCTAssertEqual(viewModel.note, "Discarded · Still Copied", "a lip-read sentence is not in Yap's history")

        // Back with nothing chosen: nothing is waited for. One chosen after all asks first.
        let unanswered = try ask()
        appear()
        XCTAssertNil(store.loadPendingKeyboardRequest())
        XCTAssertFalse(viewModel.phase.isBusy)
        viewModel.keyboardDidDisappear()
        XCTAssertNotNil(store.stageLipReadText("Yes please", requestID: unanswered))
        appear()
        XCTAssertEqual(inserted.count, 1)
        XCTAssertEqual(viewModel.pendingText, "Yes please")
        viewModel.insertPending()
        XCTAssertEqual(inserted.last, "Yes please ")

        // Yap could not be opened: nothing stays behind.
        opens = false
        viewModel.openLipReading()
        wait { store.loadPendingKeyboardRequest() == nil }
        XCTAssertNil(store.loadPendingKeyboardRequest())
        viewModel.keyboardDidDisappear()
    }

    /// A field whose app leaves out some of the optional traits, or all of them.
    private final class SilentProxy: NSObject, UITextDocumentProxy {
        static let telling = ["isSecureTextEntry", "keyboardType", "textContentType"]
        private let silent: Set<String>

        override init() { silent = Set(Self.telling) }
        init(leavingOut name: String?) { silent = name.map { [$0] } ?? [] }

        override func responds(to selector: Selector!) -> Bool {
            !silent.contains(NSStringFromSelector(selector)) && super.responds(to: selector)
        }

        @objc var isSecureTextEntry = false
        @objc var keyboardType = UIKeyboardType.default
        @objc var textContentType: UITextContentType!

        var documentContextBeforeInput: String? { nil }
        var documentContextAfterInput: String? { nil }
        var selectedText: String? { nil }
        var documentInputMode: UITextInputMode? { nil }
        let documentIdentifier = UUID()
        var hasText: Bool { false }
        func adjustTextPosition(byCharacterOffset offset: Int) {}
        func setMarkedText(_ markedText: String, selectedRange: NSRange) {}
        func unmarkText() {}
        func insertText(_ text: String) {}
        func deleteBackward() {}
    }

    // MARK: - Control

    /// Build 9's one line, put back on a keyboard that is otherwise today's: the root is
    /// laid out by constraints alone, has none for its width, and is zero wide.
    ///
    /// This is here to show that the tests above can fail. If it stops holding, the host
    /// model in this file no longer tells the two apart and needs another look.
    func testARootLaidOutByConstraintsAloneIsZeroWide() throws {
        save(.abc)
        let host = makeHost(laidOutByConstraintsAlone: true)
        host.layOut(width: 402)
        XCTAssertEqual(host.root.frame.width, 0)
        XCTAssertEqual(host.root.frame.height, host.askedHeight)
        let deck = try XCTUnwrap(host.surface).deck
        XCTAssertTrue(deck.snapshot.isCollapsed)
        XCTAssertTrue(deck.snapshot.keys.isEmpty)
    }
}
