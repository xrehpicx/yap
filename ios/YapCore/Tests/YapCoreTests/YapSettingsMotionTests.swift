import XCTest
@testable import YapCore

/// Search leading to a row, and everything else that moves in Settings, with Reduce Motion off
/// and on: the same things happen, and with it on none of them is animated.
@MainActor
final class YapSettingsMotionTests: XCTestCase {
    private typealias Curve = YapSettingsMotion.Curve

    private enum Event: Equatable {
        case wait(Duration)
        case scroll(String, Curve?)
        case clear(Curve?)
    }

    private struct Stopped: Error {}

    private let moving = YapSettingsMotion(reduceMotion: false)
    private let still = YapSettingsMotion(reduceMotion: true)

    /// Records a landing on `row`. The wait numbered `stop` is the one another search interrupts.
    private func landing(on row: String, _ motion: YapSettingsMotion, stoppingAt stop: Int? = nil) async -> [Event] {
        var events: [Event] = []
        var waits = 0
        try? await YapSettingsLanding.scroll(to: row, motion: motion, sleep: { duration in
            waits += 1
            if waits == stop { throw Stopped() }
            events.append(.wait(duration))
        }, scrollTo: { events.append(.scroll($0, $1)) })
        return events
    }

    // MARK: - Animation

    func testEveryChangeIsAnimatedOnlyWithoutReduceMotion() {
        let expected: [YapSettingsMotion.Change: Curve] = [
            .scroll: .standard, .highlightEnd: .easeOut(seconds: 0.4), .fineTune: .standard,
            .deck: .snappy(seconds: 0.2), .haptics: .snappy(seconds: 0.2), .soundCue: .easeOut(seconds: 0.12)
        ]
        for change in YapSettingsMotion.Change.allCases {
            XCTAssertEqual(moving.curve(for: change), expected[change], "\(change)")
            XCTAssertNotNil(moving.curve(for: change), "\(change)")
            XCTAssertNil(still.curve(for: change), "\(change)")
        }
    }

    // MARK: - Landing on a Row

    func testLandingInFineTuneStopsAtFineTuneFirst() async throws {
        let row = try XCTUnwrap(YapSettingsCatalog.target(for: "keyboard.autoReturn")?.row)
        let group = YapSettingsPage.keyboard.fineTuneRow
        let animated = await landing(on: row, moving)
        XCTAssertEqual(animated, [
            .wait(.milliseconds(350)), .scroll(group, .standard), .wait(.milliseconds(450)), .scroll(row, .standard)
        ])
        let reduced = await landing(on: row, still)
        XCTAssertEqual(reduced, [
            .wait(.milliseconds(350)), .scroll(group, nil), .wait(.milliseconds(450)), .scroll(row, nil)
        ])
    }

    func testLandingOnAPlainRowGoesStraightThere() async throws {
        let row = try XCTUnwrap(YapSettingsCatalog.target(for: "keyboard.trailColor")?.row)
        let animated = await landing(on: row, moving)
        XCTAssertEqual(animated, [.wait(.milliseconds(350)), .scroll(row, .standard)])
        let reduced = await landing(on: row, still)
        XCTAssertEqual(reduced, [.wait(.milliseconds(350)), .scroll(row, nil)])
    }

    func testAnotherSearchStopsALandingWhereItIs() async throws {
        let row = try XCTUnwrap(YapSettingsCatalog.target(for: "keyboard.autoReturn")?.row)
        for motion in [moving, still] {
            let early = await landing(on: row, motion, stoppingAt: 1)
            XCTAssertEqual(early, [])
            let late = await landing(on: row, motion, stoppingAt: 2)
            XCTAssertEqual(late, [
                .wait(.milliseconds(350)), .scroll(YapSettingsPage.keyboard.fineTuneRow, motion.curve(for: .scroll))
            ])
        }
    }

    // MARK: - Fine-Tune

    /// Every row in a Fine-Tune opens the one it is in, and no other.
    func testFineTuneOpensForItsOwnRows() throws {
        var opened = 0
        for setting in YapSettingsCatalog.shown.settings {
            guard let row = YapSettingsCatalog.target(for: setting.id)?.row else { continue }
            for page in YapSettingsPage.allCases {
                let isInside = setting.tier == .fineTune && setting.page == page
                XCTAssertEqual(YapSettingsLanding.opensFineTune(of: page, for: row), isInside, "\(row) on \(page)")
                if isInside { opened += 1 }
            }
        }
        XCTAssertGreaterThan(opened, 0)
        XCTAssertFalse(YapSettingsLanding.opensFineTune(of: .keyboard, for: nil))
        XCTAssertFalse(YapSettingsLanding.opensFineTune(of: .keyboard, for: "nowhere"))
    }

    // MARK: - The Highlight

    func testTheRowIsLitJustAsLongEitherWay() async {
        for (motion, curve) in [(moving, Curve.easeOut(seconds: 0.4)), (still, nil)] {
            var events: [Event] = []
            try? await YapSettingsLanding.endHighlight(
                motion: motion, sleep: { events.append(.wait($0)) }, clear: { events.append(.clear($0)) })
            XCTAssertEqual(events, [.wait(.seconds(2.5)), .clear(curve)])
        }
    }

    func testAnotherSearchKeepsItsOwnHighlight() async {
        for motion in [moving, still] {
            var cleared = false
            try? await YapSettingsLanding.endHighlight(
                motion: motion, sleep: { _ in throw Stopped() }, clear: { _ in cleared = true })
            XCTAssertFalse(cleared)
        }
    }

    // MARK: - Wiring

    /// The app decides none of this itself. One place makes a `YapSettingsMotion`, out of what
    /// iOS says just now, and the pages have no other way to animate. Spacing does not matter.
    func testTheAppAsksTheSystemAboutReduceMotion() throws {
        let app = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Yap")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        var code: [String: String] = [:]
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            code[file.deletingPathExtension().lastPathComponent] = lines.joined().filter { !$0.isWhitespace }
        }

        let made = code.values.flatMap { $0.components(separatedBy: "YapSettingsMotion(").dropFirst() }
        XCTAssertEqual(made.count, 1)
        XCTAssertTrue(try XCTUnwrap(made.first).hasPrefix("reduceMotion:reduceMotion)"))
        let reader = try XCTUnwrap(code["YapSettingsComponents"]?
            .components(separatedBy: "structYapSettingsMotionReader:DynamicProperty{").last)
        XCTAssertTrue(reader.hasPrefix("@Environment(\\.accessibilityReduceMotion)privatevarreduceMotion"))

        let uses: [String: [String]] = [
            "SettingsTabView": ["endHighlight(motion:motion,"],
            "YapSettingsComponents": ["to:focusedRow,motion:motion,", "motion.curve(for:.fineTune)"],
            "YapDeckStylePicker": ["motion.curve(for:.deck)"],
            "KeyboardSettingsView": ["motion.curve(for:.haptics)"],
            "SoundPackSettingsView": ["motion.curve(for:.soundCue)"]
        ]
        for (name, expected) in uses {
            let text = try XCTUnwrap(code[name], name)
            XCTAssertTrue(text.contains("@YapSettingsMotionReaderprivatevarmotion"), name)
            for use in expected { XCTAssertTrue(text.contains(use), "\(name): \(use)") }
            for part in text.components(separatedBy: ".animation(").dropFirst() {
                XCTAssertTrue(part.hasPrefix("motion.curve(for:"), "\(name): \(part.prefix(40))")
            }
            // The playhead of the Sound Pack page asks about Reduce Motion itself.
            if name != "SoundPackSettingsView" { XCTAssertFalse(text.contains("withAnimation"), name) }
        }
    }
}
