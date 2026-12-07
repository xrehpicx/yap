import CoreGraphics
import XCTest

@testable import yap_helper

final class HotkeySpecTests: XCTestCase {
    private func flags(_ raw: UInt64) -> CGEventFlags { CGEventFlags(rawValue: raw) }

    private let fn = CGEventFlags.maskSecondaryFn.rawValue
    private let opt = CGEventFlags.maskAlternate.rawValue
    private let cmd = CGEventFlags.maskCommand.rawValue
    private let ctrl = CGEventFlags.maskControl.rawValue
    private let shift = CGEventFlags.maskShift.rawValue
    private let leftOption: UInt64 = 0x20
    private let rightOption: UInt64 = 0x40

    func testParsesNamesAndAliases() throws {
        XCTAssertEqual(try HotkeySpec.parse("fn").description, "fn")
        XCTAssertEqual(try HotkeySpec.parse("Right-Option").description, "right_option")
        XCTAssertEqual(try HotkeySpec.parse("ctrl + opt + space").description, "ctrl+opt+space")
        XCTAssertTrue(try HotkeySpec.parse("right_command").isModifierOnly)
        XCTAssertEqual(try HotkeySpec.parse("f18").keyCode, 79)
    }

    func testRejectsBadHotkeys() {
        XCTAssertThrowsError(try HotkeySpec.parse(""))
        XCTAssertThrowsError(try HotkeySpec.parse("hyper"))
        XCTAssertThrowsError(try HotkeySpec.parse("a+b"))
    }

    func testFnAloneMatchesOnlyWithoutOtherModifiers() throws {
        let spec = try HotkeySpec.parse("fn")
        XCTAssertTrue(spec.modifiersMatch(flags(fn)))
        XCTAssertFalse(spec.modifiersMatch(flags(fn | cmd)))
        XCTAssertFalse(spec.modifiersMatch(flags(0)))
    }

    func testCapsLockDoesNotBlockTheHotkey() throws {
        let spec = try HotkeySpec.parse("fn")
        XCTAssertTrue(spec.modifiersMatch(flags(fn | CGEventFlags.maskAlphaShift.rawValue)))
    }

    func testSideSpecificModifiers() throws {
        let spec = try HotkeySpec.parse("right_option")
        XCTAssertTrue(spec.modifiersMatch(flags(opt | rightOption)))
        XCTAssertFalse(spec.modifiersMatch(flags(opt | leftOption)))
        // Releasing right option while left is still down counts as a release.
        XCTAssertTrue(spec.modifiersMatch(flags(opt | leftOption | rightOption)))
        XCTAssertFalse(spec.modifiersMatch(flags(opt | leftOption)))
    }

    func testModifierCombination() throws {
        let spec = try HotkeySpec.parse("ctrl+opt")
        XCTAssertTrue(spec.modifiersMatch(flags(ctrl | opt)))
        XCTAssertFalse(spec.modifiersMatch(flags(ctrl)))
        XCTAssertFalse(spec.modifiersMatch(flags(ctrl | opt | shift)))
    }

    func testKeyCombosIgnoreTheFnBitThatFunctionKeysCarry() throws {
        XCTAssertTrue(try HotkeySpec.parse("f18").modifiersMatch(flags(fn)))
        XCTAssertTrue(try HotkeySpec.parse("ctrl+f5").modifiersMatch(flags(ctrl | fn)))
        XCTAssertFalse(try HotkeySpec.parse("ctrl+f5").modifiersMatch(flags(fn)))
        XCTAssertFalse(try HotkeySpec.parse("space").modifiersMatch(flags(cmd)))
    }
}

final class HotkeyDisplayNameTests: XCTestCase {
    func testDisplayNames() throws {
        XCTAssertEqual(try HotkeySpec.parse("fn").displayName, "fn")
        XCTAssertEqual(try HotkeySpec.parse("right_option").displayName, "Right ⌥")
        XCTAssertEqual(try HotkeySpec.parse("ctrl+opt+space").displayName, "⌃⌥Space")
        XCTAssertEqual(try HotkeySpec.parse("cmd+shift+d").displayName, "⌘⇧D")
        XCTAssertEqual(try HotkeySpec.parse("f18").displayName, "F18")
    }
}

final class MultipleHotkeyTests: XCTestCase {
    private let fn = CGEventFlags.maskSecondaryFn.rawValue
    private let cmd = CGEventFlags.maskCommand.rawValue
    private let opt = CGEventFlags.maskAlternate.rawValue
    private let ctrl = CGEventFlags.maskControl.rawValue
    private let rightOption: UInt64 = 0x40

    func testParseAllKeepsOrderDropsDuplicatesAndBadOnes() {
        let (specs, errors) = HotkeySpec.parseAll(["fn", "globe", "hyper", "right_option", "f18"], limit: 5)
        XCTAssertEqual(specs.map(\.description), ["fn", "right_option", "f18"])
        XCTAssertEqual(errors.count, 1)
    }

    func testParseAllStopsAtTheLimit() {
        let (specs, errors) = HotkeySpec.parseAll(["fn", "right_option", "f18"], limit: 2)
        XCTAssertEqual(specs.map(\.description), ["fn", "right_option"])
        XCTAssertEqual(errors.count, 1)
    }

    func testSameComparesKeysNotSpelling() {
        XCTAssertTrue(HotkeySpec.same("fn", "globe"))
        XCTAssertTrue(HotkeySpec.same("ctrl+opt+space", "control+option+space"))
        XCTAssertFalse(HotkeySpec.same("opt", "right_option"))
    }

    func testConfigReadsAndWritesExtraHotkeys() throws {
        var config = try JSONDecoder().decode(
            Config.self, from: Data(#"{"hotkey": "fn", "extraHotkeys": ["right_option", "f18"]}"#.utf8))
        XCTAssertEqual(config.hotkeys, ["fn", "right_option", "f18"])
        // An old config with only `hotkey` still works.
        XCTAssertEqual(try JSONDecoder().decode(Config.self, from: Data(#"{"hotkey": "f18"}"#.utf8)).hotkeys, ["f18"])

        config.hotkeys = ["right_option", "a", "b", "c", "d", "e", "f"]
        XCTAssertEqual(config.hotkey, "right_option")
        XCTAssertEqual(config.extraHotkeys.count, Config.maxHotkeys - 1)
        config.hotkeys = []
        XCTAssertEqual(config.hotkeys, ["fn"])
        // The main key repeated in the extras, however it is spelled, is kept once.
        config.hotkeys = ["right_option", "f18", "Right-Option", "f18"]
        XCTAssertEqual(config.hotkeys, ["right_option", "f18"])
    }

    func testEitherHotkeyStartsAndEndsATake() throws {
        let (monitor, log) = try makeMonitor(["fn", "right_option", "ctrl+opt+space"])

        flagsChanged(monitor, fn)
        flagsChanged(monitor, 0)
        flagsChanged(monitor, opt | rightOption)
        flagsChanged(monitor, 0)
        XCTAssertEqual(log.events, ["down fn", "up fn", "down right_option", "up right_option"])

        log.events = []
        XCTAssertTrue(key(monitor, 49, down: true, flags: ctrl | opt))
        XCTAssertTrue(key(monitor, 49, down: true, flags: ctrl | opt))  // repeat
        XCTAssertTrue(key(monitor, 49, down: false, flags: ctrl | opt))
        XCTAssertEqual(log.events, ["down ctrl+opt+space", "up ctrl+opt+space"])
    }

    func testOnlyOneHotkeyIsHeldAtATime() throws {
        let (monitor, log) = try makeMonitor(["fn", "f18"])
        flagsChanged(monitor, fn)
        // F18 while fn is held is just another key, which cancels a modifier-only take.
        XCTAssertFalse(key(monitor, 79, down: true, flags: fn))
        flagsChanged(monitor, 0)
        XCTAssertEqual(log.events, ["down fn", "other", "up fn"])

        log.events = []
        XCTAssertTrue(key(monitor, 79, down: true, flags: fn))
        flagsChanged(monitor, fn)  // modifier noise while the key combo is held
        XCTAssertTrue(key(monitor, 79, down: false, flags: fn))
        XCTAssertEqual(log.events, ["down f18", "up f18"])
    }

    func testMouseButtonsParseAndDisplay() throws {
        XCTAssertEqual(try HotkeySpec.parse("middle_click").mouseButton, 2)
        XCTAssertEqual(try HotkeySpec.parse("mouse4").mouseButton, 3)
        XCTAssertEqual(try HotkeySpec.parse("cmd+mouse_forward").mouseButton, 4)
        XCTAssertFalse(try HotkeySpec.parse("middle_click").isModifierOnly)
        XCTAssertThrowsError(try HotkeySpec.parse("a+middle_click"))
        XCTAssertThrowsError(try HotkeySpec.parse("mouse_back+mouse_forward"))
        XCTAssertTrue(HotkeySpec.same("middle_click", "mouse3"))
        XCTAssertFalse(HotkeySpec.same("middle_click", "cmd+middle_click"))
        XCTAssertEqual(try HotkeySpec.parse("middle_click").displayName, "Middle Click")
        XCTAssertEqual(try HotkeySpec.parse("cmd+mouse_back").displayName, "⌘ Mouse Back")
        XCTAssertEqual(HotkeySpec.mouseToken(for: 3), "mouse_back")
        XCTAssertNil(HotkeySpec.mouseToken(for: 0))
        XCTAssertNil(HotkeySpec.mouseToken(for: 5))
    }

    func testMouseButtonHotkeys() throws {
        let (monitor, log) = try makeMonitor(["fn", "middle_click", "cmd+mouse_back"])
        XCTAssertTrue(mouse(monitor, button: 2, down: true, flags: 0))
        XCTAssertFalse(key(monitor, 0, down: true, flags: 0))  // typing while it is held passes through
        XCTAssertTrue(mouse(monitor, button: 2, down: false, flags: 0))
        XCTAssertEqual(log.events, ["down middle_click", "up middle_click"])

        log.events = []
        XCTAssertFalse(mouse(monitor, button: 3, down: true, flags: 0))  // needs ⌘
        XCTAssertFalse(mouse(monitor, button: 3, down: false, flags: 0))
        XCTAssertTrue(mouse(monitor, button: 3, down: true, flags: cmd))
        XCTAssertTrue(mouse(monitor, button: 3, down: false, flags: cmd))
        XCTAssertFalse(mouse(monitor, button: 4, down: true, flags: 0))  // not a hotkey
        XCTAssertEqual(log.events, ["down cmd+mouse_back", "up cmd+mouse_back"])

        // A middle click while fn is held is just a click.
        log.events = []
        flagsChanged(monitor, fn)
        XCTAssertFalse(mouse(monitor, button: 2, down: true, flags: fn))
        XCTAssertFalse(mouse(monitor, button: 2, down: false, flags: fn))
        flagsChanged(monitor, 0)
        XCTAssertEqual(log.events, ["down fn", "up fn"])
    }

    func testLettingGoOfPartOfANestedHotkeyDoesNotStartTheSmallerOne() throws {
        let (monitor, log) = try makeMonitor(["ctrl", "ctrl+opt"])
        flagsChanged(monitor, ctrl)
        flagsChanged(monitor, ctrl | opt)  // adding ⌥ moves on to ⌃⌥
        flagsChanged(monitor, ctrl)  // letting go of ⌥ ends ⌃⌥ without starting ⌃
        flagsChanged(monitor, 0)
        XCTAssertEqual(log.events, ["down ctrl", "up ctrl", "down ctrl+opt", "up ctrl+opt"])

        // Holding fn through an unrelated modifier does not restart it either.
        let (fnMonitor, fnLog) = try makeMonitor(["fn"])
        flagsChanged(fnMonitor, fn)
        flagsChanged(fnMonitor, fn | ctrl)
        flagsChanged(fnMonitor, fn)
        flagsChanged(fnMonitor, 0)
        XCTAssertEqual(fnLog.events, ["down fn", "up fn"])
    }

    func testOtherKeysPassThroughWhenNothingIsHeld() throws {
        let (monitor, log) = try makeMonitor(["fn", "ctrl+opt+space"])
        XCTAssertFalse(key(monitor, 49, down: true, flags: 0))
        XCTAssertFalse(key(monitor, 0, down: true, flags: ctrl | opt))
        XCTAssertEqual(log.events, [])
    }

    func testStandaloneFnIsSwallowedWhenFnIsAHotkey() throws {
        let (fnMonitor, log) = try makeMonitor(["fn"])
        XCTAssertTrue(flagsChanged(fnMonitor, fn, keyCode: 63))
        XCTAssertTrue(flagsChanged(fnMonitor, 0, keyCode: 63))
        XCTAssertEqual(log.events, ["down fn", "up fn"])

        // External Magic Keyboard Globe key (keyCode 179) is also swallowed.
        XCTAssertTrue(flagsChanged(fnMonitor, fn, keyCode: 179))
        XCTAssertTrue(flagsChanged(fnMonitor, 0, keyCode: 179))

        // Fn with another modifier is NOT swallowed.
        XCTAssertFalse(flagsChanged(fnMonitor, fn | cmd, keyCode: 63))

        // When fn is NOT a configured hotkey, bare fn passes through untouched.
        let (optMonitor, _) = try makeMonitor(["right_option"])
        XCTAssertFalse(flagsChanged(optMonitor, fn, keyCode: 63))
        XCTAssertFalse(flagsChanged(optMonitor, 0, keyCode: 63))
    }

    func testModifierTokenSupportsBuiltInAndExternalFnKey() {
        XCTAssertEqual(HotkeySpec.modifierToken(for: 63), "fn")
        XCTAssertEqual(HotkeySpec.modifierToken(for: 179), "fn")
    }

    func testReadClipboardHotkeyTriggersIndependentlyAndDeduplicates() throws {
        let dictation = try [HotkeySpec.parse("fn")]
        let meeting = try HotkeySpec.parse("ctrl+opt+m")
        let readSpec = try HotkeySpec.parse("ctrl+opt+r")

        // Duplicates against dictation or meeting hotkeys are rejected.
        let dupDict = HotkeyMonitor(specs: dictation, meetingSpec: meeting, readClipboardSpec: try HotkeySpec.parse("fn"))
        XCTAssertNil(dupDict.readClipboardSpec)
        let dupMeeting = HotkeyMonitor(
            specs: dictation, meetingSpec: meeting, readClipboardSpec: try HotkeySpec.parse("ctrl+opt+m"))
        XCTAssertNil(dupMeeting.readClipboardSpec)

        // Key-combo readClipboardSpec fires once on keyDown (swallowing keyDown, repeats, and keyUp).
        let monitor = HotkeyMonitor(specs: dictation, meetingSpec: meeting, readClipboardSpec: readSpec)
        var readToggles = 0
        var meetingToggles = 0
        monitor.onReadClipboardToggle = { readToggles += 1 }
        monitor.onMeetingToggle = { meetingToggles += 1 }

        // 'r' is virtual keyCode 15 on US ANSI keyboard.
        XCTAssertTrue(key(monitor, 15, down: true, flags: ctrl | opt))
        XCTAssertTrue(key(monitor, 15, down: true, flags: ctrl | opt)) // repeat swallowed without refiring
        XCTAssertTrue(key(monitor, 15, down: false, flags: ctrl | opt))
        XCTAssertEqual(readToggles, 1)
        XCTAssertEqual(meetingToggles, 0)

        // Modifier-only readClipboardSpec fires on clean release and is cancelled if another key is pressed.
        let modMonitor = HotkeyMonitor(
            specs: dictation, meetingSpec: meeting, readClipboardSpec: try HotkeySpec.parse("right_option"))
        var modToggles = 0
        modMonitor.onReadClipboardToggle = { modToggles += 1 }
        _ = flagsChanged(modMonitor, opt | rightOption)
        _ = flagsChanged(modMonitor, 0)
        XCTAssertEqual(modToggles, 1)

        _ = flagsChanged(modMonitor, opt | rightOption)
        _ = key(modMonitor, 0, down: true, flags: opt | rightOption) // cancelled by typing 'a'
        _ = flagsChanged(modMonitor, 0)
        XCTAssertEqual(modToggles, 1)
    }

    // MARK: - Helpers

    private final class Log {
        var events: [String] = []
    }

    private func makeMonitor(_ hotkeys: [String]) throws -> (HotkeyMonitor, Log) {
        let monitor = HotkeyMonitor(specs: try hotkeys.map(HotkeySpec.parse))
        let log = Log()
        monitor.onDown = { log.events.append("down \($0.description)") }
        monitor.onUp = { log.events.append("up \($0.description)") }
        monitor.onOtherKey = { log.events.append("other") }
        return (monitor, log)
    }

    @discardableResult
    private func flagsChanged(_ monitor: HotkeyMonitor, _ flags: UInt64, keyCode: CGKeyCode = 0) -> Bool {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true)!
        event.type = .flagsChanged
        event.flags = CGEventFlags(rawValue: flags)
        return monitor.handle(type: .flagsChanged, event: event)
    }

    @discardableResult
    private func mouse(_ monitor: HotkeyMonitor, button: Int64, down: Bool, flags: UInt64) -> Bool {
        let event = CGEvent(
            mouseEventSource: nil, mouseType: down ? .otherMouseDown : .otherMouseUp, mouseCursorPosition: .zero,
            mouseButton: CGMouseButton(rawValue: UInt32(button))!)!
        event.setIntegerValueField(.mouseEventButtonNumber, value: button)
        event.flags = CGEventFlags(rawValue: flags)
        return monitor.handle(type: down ? .otherMouseDown : .otherMouseUp, event: event)
    }

    @discardableResult
    private func key(_ monitor: HotkeyMonitor, _ code: CGKeyCode, down: Bool, flags: UInt64) -> Bool {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
        event.flags = CGEventFlags(rawValue: flags)
        return monitor.handle(type: down ? .keyDown : .keyUp, event: event)
    }
}
