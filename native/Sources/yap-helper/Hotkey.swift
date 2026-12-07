import CoreGraphics
import Foundation

/// A parsed hotkey: either modifiers alone ("fn", "right_option", "ctrl+opt"),
/// modifiers plus one key ("ctrl+opt+space", "f18"), or modifiers plus one mouse button
/// ("middle_click", "cmd+mouse_back"), optionally prefixed with "double:" or "triple:"
/// for multi-tap / double-click triggers (e.g. "double:cmd+c", "double:right_option").
struct HotkeySpec {
    /// Raw flag bits that must all be set. Side-specific modifiers use the
    /// device-dependent bits so left and right can be told apart.
    var requiredBits: UInt64 = 0
    /// The device-independent modifiers implied by `requiredBits`.
    var requiredModifiers: UInt64 = 0
    var keyCode: Int64?
    /// A mouse button number as CGEvent reports it: 2 middle, 3 back, 4 forward.
    var mouseButton: Int64?
    /// Number of consecutive taps/clicks required to trigger (1 = normal, 2 = double, 3 = triple).
    var tapCount: Int = 1
    var description = ""

    var isModifierOnly: Bool { keyCode == nil && mouseButton == nil }
    var isMultiTap: Bool { tapCount > 1 }

    /// The shortcut description without any `double:` / `triple:` prefix.
    var baseDescription: String {
        if description.hasPrefix("double:") { return String(description.dropFirst("double:".count)) }
        if description.hasPrefix("triple:") { return String(description.dropFirst("triple:".count)) }
        return description
    }

    /// Returns a canonical spec string with the requested `tapCount` (1, 2, or 3).
    func withTapCount(_ count: Int) -> String {
        let clamped = min(max(count, 1), 3)
        switch clamped {
        case 2: return "double:\(baseDescription)"
        case 3: return "triple:\(baseDescription)"
        default: return baseDescription
        }
    }

    static let modifierMask: UInt64 =
        CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue
        | CGEventFlags.maskCommand.rawValue | CGEventFlags.maskShift.rawValue
        | CGEventFlags.maskSecondaryFn.rawValue

    /// Every modifier bit, including the left/right ones, for telling when a modifier goes down.
    static let pressedMask: UInt64 = modifierMask | 0x207F

    static let fn = CGEventFlags.maskSecondaryFn.rawValue
    private static let ctrl = CGEventFlags.maskControl.rawValue
    private static let opt = CGEventFlags.maskAlternate.rawValue
    private static let cmd = CGEventFlags.maskCommand.rawValue
    private static let shift = CGEventFlags.maskShift.rawValue

    // name -> (bits that must be set, device-independent modifier)
    private static let modifiers: [String: (UInt64, UInt64)] = [
        "fn": (fn, fn), "globe": (fn, fn),
        "ctrl": (ctrl, ctrl), "control": (ctrl, ctrl),
        "left_control": (0x1, ctrl), "right_control": (0x2000, ctrl),
        "opt": (opt, opt), "option": (opt, opt), "alt": (opt, opt),
        "left_option": (0x20, opt), "right_option": (0x40, opt),
        "cmd": (cmd, cmd), "command": (cmd, cmd),
        "left_command": (0x08, cmd), "right_command": (0x10, cmd),
        "shift": (shift, shift),
        "left_shift": (0x02, shift), "right_shift": (0x04, shift),
    ]

    private static let keys: [String: Int64] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11,
        "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21,
        "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29, "o": 31, "u": 32, "i": 34, "p": 35,
        "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
        "return": 36, "tab": 48, "space": 49, "delete": 51, "escape": 53, "`": 50,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
        "f9": 101, "f10": 109, "f11": 103, "f12": 111, "f13": 105, "f14": 107, "f15": 113,
        "f16": 106, "f17": 64, "f18": 79, "f19": 80, "f20": 90,
    ]

    /// Only the middle and side buttons; the left and right buttons are never hotkeys.
    private static let mouseButtons: [String: Int64] = [
        "middle_click": 2, "middle_mouse": 2, "mouse3": 2,
        "mouse_back": 3, "mouse4": 3,
        "mouse_forward": 4, "mouse5": 4,
    ]

    /// Maps a mouse button number back to its canonical token for the hotkey recorder UI.
    static func mouseToken(for buttonNumber: Int) -> String? {
        switch buttonNumber {
        case 2: return "middle_click"
        case 3: return "mouse_back"
        case 4: return "mouse_forward"
        default: return nil
        }
    }

    /// Maps a virtual key code back to its canonical token for the hotkey recorder UI.
    static func keyToken(for keyCode: UInt16) -> String? {
        let target = Int64(keyCode)
        return keys.first(where: { $0.value == target })?.key
    }

    /// Maps a single modifier-key press (keyCode from NSEvent.flagsChanged) to a canonical modifier token.
    static func modifierToken(for keyCode: UInt16) -> String? {
        switch keyCode {
        case 63, 179: return "fn"
        case 59: return "left_control"
        case 62: return "right_control"
        case 58: return "left_option"
        case 61: return "right_option"
        case 55: return "left_command"
        case 54: return "right_command"
        case 56: return "left_shift"
        case 60: return "right_shift"
        default: return nil
        }
    }

    /// How the hotkey is written in menus: "fn", "Right ⌥", "⌃⌥Space", "2× ⌘C".
    var displayName: String {
        let symbols: [String: String] = [
            "fn": "fn", "globe": "fn", "ctrl": "⌃", "control": "⌃", "opt": "⌥", "option": "⌥", "alt": "⌥",
            "cmd": "⌘", "command": "⌘", "shift": "⇧",
            "middle_click": "Middle Click", "middle_mouse": "Middle Click", "mouse3": "Middle Click",
            "mouse_back": "Mouse Back", "mouse4": "Mouse Back",
            "mouse_forward": "Mouse Forward", "mouse5": "Mouse Forward",
        ]
        let parts = baseDescription.split(separator: "+").map { token -> String in
            let name = String(token)
            if let symbol = symbols[name] { return symbol }
            if let side = ["left_", "right_"].first(where: { name.hasPrefix($0) }),
                let symbol = symbols[String(name.dropFirst(side.count))]
            {
                return (side == "left_" ? "Left " : "Right ") + symbol
            }
            return name.count == 1 ? name.uppercased() : name.prefix(1).uppercased() + name.dropFirst()
        }
        // Symbol runs like ⌃⌥Space read as one chord; "Right ⌥" and "fn" need spacing.
        let spaced = parts.contains { $0.contains(" ") || $0 == "fn" }
        let base = parts.joined(separator: spaced ? " " : "")
        return tapCount > 1 ? "\(tapCount)× \(base)" : base
    }

    struct ParseError: Error, CustomStringConvertible {
        let description: String
    }

    /// True when both press the same physical keys AND require the same tap count.
    func sameKeys(as other: HotkeySpec) -> Bool {
        samePhysicalKeys(as: other) && tapCount == other.tapCount
    }

    /// True when both refer to the same physical key/modifiers/mouse button regardless of tap count.
    func samePhysicalKeys(as other: HotkeySpec) -> Bool {
        requiredBits == other.requiredBits && keyCode == other.keyCode && mouseButton == other.mouseButton
    }

    /// True when both strings parse to the same keys. Unparseable strings only match themselves.
    static func same(_ a: String, _ b: String) -> Bool {
        guard let left = try? parse(a), let right = try? parse(b) else { return a == b }
        return left.sameKeys(as: right)
    }

    /// Parses several hotkeys, keeping the order they are given in. Ones that do not parse or
    /// repeat an earlier one are skipped, and only the first `limit` are kept; `errors` says why.
    static func parseAll(_ texts: [String], limit: Int) -> (specs: [HotkeySpec], errors: [String]) {
        var specs: [HotkeySpec] = []
        var errors: [String] = []
        for text in texts {
            do {
                let spec = try parse(text)
                if specs.contains(where: { $0.sameKeys(as: spec) }) { continue }
                guard specs.count < limit else {
                    errors.append("only \(limit) hotkeys are allowed; ignoring \"\(text)\"")
                    continue
                }
                specs.append(spec)
            } catch {
                errors.append("\(error)")
            }
        }
        return (specs, errors)
    }

    static func parse(_ text: String) throws -> HotkeySpec {
        var spec = HotkeySpec()
        var body = text.trimmingCharacters(in: .whitespaces).lowercased()
        let doublePrefixes = ["double:", "double_tap:", "double-tap:", "2x:"]
        let triplePrefixes = ["triple:", "triple_tap:", "triple-tap:", "3x:"]
        if let prefix = doublePrefixes.first(where: { body.hasPrefix($0) }) {
            spec.tapCount = 2
            body = String(body.dropFirst(prefix.count))
        } else if let prefix = triplePrefixes.first(where: { body.hasPrefix($0) }) {
            spec.tapCount = 3
            body = String(body.dropFirst(prefix.count))
        }
        let tokens = body.split(separator: "+").map {
            $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "-", with: "_")
        }
        guard !tokens.isEmpty else { throw ParseError(description: "hotkey is empty") }
        for token in tokens {
            if let (bits, modifier) = modifiers[token] {
                spec.requiredBits |= bits
                spec.requiredModifiers |= modifier
            } else if let code = keys[token] {
                guard spec.isModifierOnly else {
                    throw ParseError(description: "hotkey \"\(text)\" has more than one non-modifier key")
                }
                spec.keyCode = code
            } else if let button = mouseButtons[token] {
                guard spec.isModifierOnly else {
                    throw ParseError(description: "hotkey \"\(text)\" has more than one non-modifier key")
                }
                spec.mouseButton = button
            } else {
                throw ParseError(description: "unknown key \"\(token)\" in hotkey \"\(text)\"")
            }
        }
        let base = tokens.joined(separator: "+")
        switch spec.tapCount {
        case 2: spec.description = "double:\(base)"
        case 3: spec.description = "triple:\(base)"
        default: spec.description = base
        }
        return spec
    }

    /// True when exactly this hotkey's modifiers are down and no others.
    func modifiersMatch(_ flags: CGEventFlags) -> Bool {
        let raw = flags.rawValue
        var relevant = HotkeySpec.modifierMask
        // Function and arrow keys report fn as set, so only compare it when it is part of the hotkey.
        if !isModifierOnly && requiredModifiers & HotkeySpec.fn == 0 { relevant &= ~HotkeySpec.fn }
        return raw & requiredBits == requiredBits && raw & relevant == requiredModifiers
    }
}

/// Watches the keyboard with a session event tap and reports hotkey transitions.
/// Any of `specs` starts a take; while one is held the others are ignored.
/// Needs the Accessibility permission; `start()` returns false until it is granted.
final class HotkeyMonitor {
    /// Marks events this process posts, so the tap can ignore its own ⌘V.
    static let syntheticEventTag: Int64 = 0x7961_7021

    /// The hotkeys, the main one first. Never empty.
    let specs: [HotkeySpec]
    /// Optional separate hotkey that toggles Meeting Recording start/stop.
    let meetingSpec: HotkeySpec?
    /// Optional separate hotkey that starts reading clipboard aloud or stops active narration.
    let readClipboardSpec: HotkeySpec?
    /// Called with the hotkey that was pressed, and later with the same one when it is released.
    var onDown: ((HotkeySpec) -> Void)?
    var onUp: ((HotkeySpec) -> Void)?
    /// Called when `meetingSpec` is pressed to start or stop a meeting recording.
    var onMeetingToggle: (() -> Void)?
    /// Called when `readClipboardSpec` is pressed to read the clipboard or stop narration.
    var onReadClipboardToggle: (() -> Void)?
    /// A different key was pressed while a modifier-only hotkey was held.
    var onOtherKey: (() -> Void)?
    /// Escape was pressed. Return true to swallow it.
    var onEscape: (() -> Bool)?
    /// Space was pressed while a modifier-only hotkey was held. Return true to swallow it
    /// (Yap uses it to lock into hands-free mode) instead of treating it as another key.
    var onSpaceWhileHeld: (() -> Bool)?

    /// Maximum gap between taps/clicks for `double:` and `triple:` shortcuts.
    static let multiTapWindow: TimeInterval = 0.40
    /// Clock used for multi-tap timing; replaceable in unit tests.
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    private struct TapTracker {
        var count = 0
        var lastAt: TimeInterval = 0

        mutating func register(at timestamp: TimeInterval, required: Int, window: TimeInterval) -> Bool {
            guard required > 1 else {
                count = 0
                lastAt = timestamp
                return true
            }
            if count > 0, (timestamp - lastAt) <= window {
                count += 1
            } else {
                count = 1
            }
            lastAt = timestamp
            if count >= required {
                count = 0
                return true
            }
            return false
        }

        mutating func reset() {
            count = 0
            lastAt = 0
        }
    }

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    /// The hotkey being held, if any.
    private var held: HotkeySpec?
    /// Multi-tap streaks per dictation hotkey description.
    private var dictationTaps: [String: TapTracker] = [:]
    /// Active key/mouse/modifier tracking for `meetingSpec`, kept independent from dictation `held`.
    private var meetingHeldKeyCode: Int64?
    private var meetingHeldMouseButton: Int64?
    private var meetingModifierPending = false
    private var meetingTaps = TapTracker()
    /// Active key/mouse/modifier tracking for `readClipboardSpec`, kept independent from dictation/meeting.
    private var readClipboardHeldKeyCode: Int64?
    private var readClipboardHeldMouseButton: Int64?
    private var readClipboardModifierPending = false
    private var readClipboardTaps = TapTracker()
    /// Pending lower-tap trigger waiting for a higher-tap shortcut sharing the exact same physical key
    /// (e.g. `Right ⌥` vs `2× Right ⌥`) so a double-tap doesn't also fire the single-tap action.
    private var pendingDisambiguatedAction: DispatchWorkItem?
    /// Injectable delay scheduler for tests; defaults to `DispatchQueue.main.asyncAfter`.
    var scheduleDelayed: (TimeInterval, DispatchWorkItem) -> Void = { delay, item in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
    /// The modifiers down at the last flagsChanged event.
    private var lastPressed: UInt64 = 0
    private var swallowSpaceUp = false

    /// True when Meeting toggle and Read clipboard share the exact same physical key with different tap counts.
    private var sharesPhysicalKeysBetweenMeetingAndRead: Bool {
        guard let meetingSpec, let readClipboardSpec else { return false }
        return meetingSpec.samePhysicalKeys(as: readClipboardSpec) && meetingSpec.tapCount != readClipboardSpec.tapCount
    }

    private func cancelPendingDisambiguatedAction() {
        pendingDisambiguatedAction?.cancel()
        pendingDisambiguatedAction = nil
    }

    private func triggerMeetingToggle() {
        guard let meetingSpec else { return }
        if sharesPhysicalKeysBetweenMeetingAndRead, let readClipboardSpec {
            if meetingSpec.tapCount < readClipboardSpec.tapCount {
                cancelPendingDisambiguatedAction()
                let work = DispatchWorkItem { [weak self] in
                    self?.pendingDisambiguatedAction = nil
                    self?.onMeetingToggle?()
                }
                pendingDisambiguatedAction = work
                scheduleDelayed(Self.multiTapWindow, work)
                return
            } else {
                // Higher-tap shortcut won: cancel any pending lower-tap action from tap 1.
                cancelPendingDisambiguatedAction()
                readClipboardTaps.reset()
            }
        }
        onMeetingToggle?()
    }

    private func triggerReadClipboardToggle() {
        guard let readClipboardSpec else { return }
        if sharesPhysicalKeysBetweenMeetingAndRead, let meetingSpec {
            if readClipboardSpec.tapCount < meetingSpec.tapCount {
                cancelPendingDisambiguatedAction()
                let work = DispatchWorkItem { [weak self] in
                    self?.pendingDisambiguatedAction = nil
                    self?.onReadClipboardToggle?()
                }
                pendingDisambiguatedAction = work
                scheduleDelayed(Self.multiTapWindow, work)
                return
            } else {
                // Higher-tap shortcut won: cancel any pending lower-tap action from tap 1.
                cancelPendingDisambiguatedAction()
                meetingTaps.reset()
            }
        }
        onReadClipboardToggle?()
    }

    init(specs: [HotkeySpec], meetingSpec: HotkeySpec? = nil, readClipboardSpec: HotkeySpec? = nil) {
        precondition(!specs.isEmpty, "HotkeyMonitor needs at least one hotkey")
        self.specs = specs
        // Never allow meetingSpec to duplicate a dictation hotkey.
        if let meetingSpec, !specs.contains(where: { $0.sameKeys(as: meetingSpec) }) {
            self.meetingSpec = meetingSpec
        } else {
            self.meetingSpec = nil
        }
        // Never allow readClipboardSpec to duplicate a dictation or meeting hotkey.
        if let readClipboardSpec,
            !specs.contains(where: { $0.sameKeys(as: readClipboardSpec) }),
            self.meetingSpec.map({ !$0.sameKeys(as: readClipboardSpec) }) ?? true
        {
            self.readClipboardSpec = readClipboardSpec
        } else {
            self.readClipboardSpec = nil
        }
    }

    /// The main hotkey, the one menus and hints name.
    var primary: HotkeySpec { specs[0] }

    var isRunning: Bool { tap != nil }

    /// True when standalone `fn` / Globe is one of Yap's configured hotkeys, so bare `fn` taps
    /// are swallowed before macOS opens the Emoji & Symbols picker.
    private var swallowsStandaloneFn: Bool {
        specs.contains { $0.isModifierOnly && $0.requiredModifiers == HotkeySpec.fn }
    }
    /// Set while a bare `fn` down event was swallowed, so its matching release is also swallowed.
    private var swallowedFnDown = false

    func start() -> Bool {
        guard tap == nil else { return true }
        var mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
        // Mouse buttons are watched only when one is a hotkey, so clicks never pass through Yap otherwise.
        if specs.contains(where: { $0.mouseButton != nil })
            || meetingSpec?.mouseButton != nil
            || readClipboardSpec?.mouseButton != nil
        {
            mask |= (1 << CGEventType.otherMouseDown.rawValue) | (1 << CGEventType.otherMouseUp.rawValue)
        }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
            return monitor.handle(type: type, event: event) ? nil : Unmanaged.passUnretained(event)
        }
        // Prefer `.cghidEventTap` so standalone `fn` / Globe is intercepted before HIToolbox opens
        // the Emoji & Symbols picker; fall back to `.cgSessionEventTap` if unavailable.
        let created =
            CGEvent.tapCreate(
                tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                eventsOfInterest: mask, callback: callback,
                userInfo: Unmanaged.passUnretained(self).toOpaque())
            ?? CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                eventsOfInterest: mask, callback: callback,
                userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap = created else { return false }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.source = source
        return true
    }

    /// Removes the event tap, so keys reach other apps without passing through Yap at all.
    func stop() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(tap)
        self.tap = nil
        source = nil
        held = nil
        dictationTaps.removeAll()
        meetingHeldKeyCode = nil
        meetingHeldMouseButton = nil
        meetingModifierPending = false
        meetingTaps.reset()
        readClipboardHeldKeyCode = nil
        readClipboardHeldMouseButton = nil
        readClipboardModifierPending = false
        readClipboardTaps.reset()
        cancelPendingDisambiguatedAction()
        lastPressed = 0
        swallowSpaceUp = false
        swallowedFnDown = false
    }

    /// Returns true when the event should be swallowed. Internal so tests can drive it.
    func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            swallowedFnDown = false
            swallowSpaceUp = false
            dictationTaps.removeAll()
            meetingHeldKeyCode = nil
            meetingHeldMouseButton = nil
            meetingModifierPending = false
            meetingTaps.reset()
            readClipboardHeldKeyCode = nil
            readClipboardHeldMouseButton = nil
            readClipboardModifierPending = false
            readClipboardTaps.reset()
            lastPressed = 0
            // If macOS disabled the tap while the hotkey was held and we missed the release,
            // check the real HID state so the microphone is never left stuck recording.
            if let held {
                let stillDown: Bool
                if held.isModifierOnly {
                    let flags = CGEventSource.flagsState(.hidSystemState)
                    stillDown = (flags.rawValue & held.requiredModifiers) == held.requiredModifiers
                } else if let keyCode = held.keyCode {
                    stillDown = CGEventSource.keyState(.hidSystemState, key: CGKeyCode(keyCode))
                } else {
                    stillDown = false
                }
                if !stillDown {
                    self.held = nil
                    onUp?(held)
                }
            }
            return false
        }
        if event.getIntegerValueField(.eventSourceUserData) == HotkeyMonitor.syntheticEventTag { return false }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        switch type {
        case .flagsChanged:
            let pressed = event.flags.rawValue & HotkeySpec.pressedMask
            let pressedMore = pressed & ~lastPressed != 0
            lastPressed = pressed
            // macOS keyCode 63 (built-in) and 179 (external Magic Keyboard) are the Fn/Globe key.
            let isFnKey = keyCode == 63 || keyCode == 179
            let otherMods = event.flags.rawValue & (HotkeySpec.modifierMask & ~HotkeySpec.fn)
            var shouldSwallowFn = false

            if let held {
                // A key combo ends on its key's release, not on modifier changes.
                guard held.isModifierOnly else { return false }
                if held.modifiersMatch(event.flags) { return false }
                let wasStandaloneFn = held.requiredModifiers == HotkeySpec.fn
                self.held = nil
                onUp?(held)
                if wasStandaloneFn && isFnKey && otherMods == 0 && swallowedFnDown {
                    swallowedFnDown = false
                    shouldSwallowFn = true
                }
            } else if isFnKey && swallowedFnDown && (event.flags.rawValue & HotkeySpec.fn) == 0 && otherMods == 0 {
                swallowedFnDown = false
                shouldSwallowFn = true
            }
            var suppressLowerRead = false
            var suppressLowerMeeting = false
            if meetingModifierPending, let meetingSpec, meetingSpec.isModifierOnly {
                if !meetingSpec.modifiersMatch(event.flags) {
                    meetingModifierPending = false
                    if !pressedMore,
                        meetingTaps.register(
                            at: now(), required: meetingSpec.tapCount, window: Self.multiTapWindow)
                    {
                        triggerMeetingToggle()
                        if sharesPhysicalKeysBetweenMeetingAndRead,
                            let readClipboardSpec, meetingSpec.tapCount > readClipboardSpec.tapCount
                        {
                            suppressLowerRead = true
                        }
                    }
                }
            }
            if readClipboardModifierPending, let readClipboardSpec, readClipboardSpec.isModifierOnly {
                if !readClipboardSpec.modifiersMatch(event.flags) {
                    readClipboardModifierPending = false
                    if !pressedMore, !suppressLowerRead,
                        readClipboardTaps.register(
                            at: now(), required: readClipboardSpec.tapCount, window: Self.multiTapWindow)
                    {
                        triggerReadClipboardToggle()
                        if sharesPhysicalKeysBetweenMeetingAndRead,
                            let meetingSpec, readClipboardSpec.tapCount > meetingSpec.tapCount
                        {
                            suppressLowerMeeting = true
                        }
                    }
                }
            }
            if suppressLowerMeeting {
                cancelPendingDisambiguatedAction()
                meetingTaps.reset()
            }
            // Only a modifier going down starts a take. Adding ⌥ to a held ⌃ moves on to a ⌃⌥ hotkey,
            // but letting go of ⌥ in ⌃⌥ must not start a ⌃ one.
            guard pressedMore else { return shouldSwallowFn }
            if let match = specs.first(where: { $0.isModifierOnly && $0.modifiersMatch(event.flags) }) {
                var tracker = dictationTaps[match.description] ?? TapTracker()
                let triggered = tracker.register(
                    at: now(), required: match.tapCount, window: Self.multiTapWindow)
                dictationTaps[match.description] = tracker
                if triggered {
                    held = match
                    onDown?(match)
                }
                if match.requiredModifiers == HotkeySpec.fn && isFnKey && otherMods == 0 && swallowsStandaloneFn {
                    swallowedFnDown = true
                    return true
                }
            } else if held == nil {
                // Evaluate independently so e.g. `Right ⌥` (read) and `2× Right ⌥` (meeting) can coexist.
                if let meetingSpec, meetingSpec.isModifierOnly, meetingSpec.modifiersMatch(event.flags) {
                    meetingModifierPending = true
                }
                if let readClipboardSpec, readClipboardSpec.isModifierOnly,
                    readClipboardSpec.modifiersMatch(event.flags)
                {
                    readClipboardModifierPending = true
                }
            }
            return shouldSwallowFn

        case .keyDown:
            if meetingModifierPending {
                meetingModifierPending = false
                meetingTaps.reset()
            }
            if readClipboardModifierPending {
                readClipboardModifierPending = false
                readClipboardTaps.reset()
            }
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if let meetingHeldKeyCode {
                if keyCode == meetingHeldKeyCode { return true }
            }
            if let readClipboardHeldKeyCode {
                if keyCode == readClipboardHeldKeyCode { return true }
            }
            let meetingMatchedKey =
                meetingSpec.map { $0.keyCode == keyCode && $0.modifiersMatch(event.flags) } ?? false
            let readMatchedKey =
                readClipboardSpec.map { $0.keyCode == keyCode && $0.modifiersMatch(event.flags) } ?? false
            if meetingMatchedKey || readMatchedKey {
                var swallow = false
                var suppressLowerRead = false
                if meetingMatchedKey, let meetingSpec {
                    if !isRepeat,
                        meetingTaps.register(at: now(), required: meetingSpec.tapCount, window: Self.multiTapWindow)
                    {
                        meetingHeldKeyCode = keyCode
                        triggerMeetingToggle()
                        if sharesPhysicalKeysBetweenMeetingAndRead,
                            let readClipboardSpec, meetingSpec.tapCount > readClipboardSpec.tapCount
                        {
                            suppressLowerRead = true
                        }
                        swallow = true
                    } else if meetingSpec.tapCount == 1 {
                        swallow = true
                    }
                }
                if readMatchedKey, !suppressLowerRead, let readClipboardSpec {
                    if !isRepeat,
                        readClipboardTaps.register(
                            at: now(), required: readClipboardSpec.tapCount, window: Self.multiTapWindow)
                    {
                        readClipboardHeldKeyCode = keyCode
                        triggerReadClipboardToggle()
                        swallow = true
                    } else if readClipboardSpec.tapCount == 1 {
                        swallow = true
                    }
                }
                return swallow
            }
            if keyCode == 53, onEscape?() == true { return true }
            if let held {
                if !held.isModifierOnly {
                    // Key repeat while held; other keys pass through untouched.
                    return keyCode == held.keyCode
                }
                if keyCode == 49, onSpaceWhileHeld?() == true {
                    swallowSpaceUp = true
                    return true
                }
                onOtherKey?()
                return false
            }
            guard let match = specs.first(where: { $0.keyCode == keyCode && $0.modifiersMatch(event.flags) }) else {
                // An unrelated key breaks any pending modifier multi-tap streak.
                dictationTaps.removeAll()
                return false
            }
            guard !isRepeat else { return match.tapCount == 1 }
            var tracker = dictationTaps[match.description] ?? TapTracker()
            let triggered = tracker.register(at: now(), required: match.tapCount, window: Self.multiTapWindow)
            dictationTaps[match.description] = tracker
            if triggered {
                held = match
                onDown?(match)
                return true
            }
            return match.tapCount == 1

        case .keyUp:
            if let meetingHeldKeyCode, keyCode == meetingHeldKeyCode {
                self.meetingHeldKeyCode = nil
                return true
            }
            if let readClipboardHeldKeyCode, keyCode == readClipboardHeldKeyCode {
                self.readClipboardHeldKeyCode = nil
                return true
            }
            if keyCode == 49, swallowSpaceUp {
                swallowSpaceUp = false
                return true
            }
            guard let held, let hotkey = held.keyCode, keyCode == hotkey else { return false }
            self.held = nil
            onUp?(held)
            return true

        case .otherMouseDown:
            if meetingModifierPending {
                meetingModifierPending = false
                meetingTaps.reset()
            }
            if readClipboardModifierPending {
                readClipboardModifierPending = false
                readClipboardTaps.reset()
            }
            let button = event.getIntegerValueField(.mouseEventButtonNumber)
            if let meetingHeldMouseButton, meetingHeldMouseButton == button { return true }
            if let readClipboardHeldMouseButton, readClipboardHeldMouseButton == button { return true }
            let meetingMatchedMouse =
                meetingSpec.map { $0.mouseButton == button && $0.modifiersMatch(event.flags) } ?? false
            let readMatchedMouse =
                readClipboardSpec.map { $0.mouseButton == button && $0.modifiersMatch(event.flags) } ?? false
            if meetingMatchedMouse || readMatchedMouse {
                var swallow = false
                var suppressLowerRead = false
                if meetingMatchedMouse, let meetingSpec {
                    if meetingTaps.register(at: now(), required: meetingSpec.tapCount, window: Self.multiTapWindow) {
                        meetingHeldMouseButton = button
                        triggerMeetingToggle()
                        if sharesPhysicalKeysBetweenMeetingAndRead,
                            let readClipboardSpec, meetingSpec.tapCount > readClipboardSpec.tapCount
                        {
                            suppressLowerRead = true
                        }
                        swallow = true
                    } else if meetingSpec.tapCount == 1 {
                        swallow = true
                    }
                }
                if readMatchedMouse, !suppressLowerRead, let readClipboardSpec {
                    if readClipboardTaps.register(
                        at: now(), required: readClipboardSpec.tapCount, window: Self.multiTapWindow)
                    {
                        readClipboardHeldMouseButton = button
                        triggerReadClipboardToggle()
                        swallow = true
                    } else if readClipboardSpec.tapCount == 1 {
                        swallow = true
                    }
                }
                return swallow
            }
            if let held { return held.mouseButton == button }
            guard let match = specs.first(where: { $0.mouseButton == button && $0.modifiersMatch(event.flags) }) else {
                return false
            }
            var tracker = dictationTaps[match.description] ?? TapTracker()
            let triggered = tracker.register(at: now(), required: match.tapCount, window: Self.multiTapWindow)
            dictationTaps[match.description] = tracker
            if triggered {
                held = match
                onDown?(match)
                return true
            }
            return match.tapCount == 1

        case .otherMouseUp:
            let button = event.getIntegerValueField(.mouseEventButtonNumber)
            if let meetingHeldMouseButton, meetingHeldMouseButton == button {
                self.meetingHeldMouseButton = nil
                return true
            }
            if let readClipboardHeldMouseButton, readClipboardHeldMouseButton == button {
                self.readClipboardHeldMouseButton = nil
                return true
            }
            guard let held, held.mouseButton == button else { return false }
            self.held = nil
            onUp?(held)
            return true

        default:
            return false
        }
    }
}
