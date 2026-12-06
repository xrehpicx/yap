import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Puts transcribed text where the user is typing, or on the clipboard when they are not.
enum Inserter {
    enum Focus: String {
        /// A text input has keyboard focus.
        case text
        /// Something that is clearly not a text input has focus.
        case none
        /// The app does not say. Common in Electron apps and some terminals.
        case unknown
    }

    enum Delivery: String {
        /// Pasted into the focused input; the previous clipboard was put back.
        case pasted
        /// Pasted, and the text was left on the clipboard in case the paste went nowhere.
        case pastedAndCopied = "pasted+copied"
        /// Only copied to the clipboard.
        case copied
    }

    private static let textRoles: Set<String> = [
        kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField",
    ]

    /// Roles that can host an editable region the accessibility tree does not describe.
    private static let ambiguousRoles: Set<String> = [
        "AXWebArea", kAXGroupRole, kAXScrollAreaRole, kAXWindowRole, kAXApplicationRole,
        kAXUnknownRole, kAXLayoutAreaRole, kAXSplitGroupRole, "",
    ]

    static func focus() -> Focus {
        guard let element = focusedElement() else { return .unknown }
        let role = stringAttribute(element, kAXRoleAttribute) ?? ""
        if textRoles.contains(role) { return .text }

        var settable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success,
            settable.boolValue
        {
            return .text
        }
        return ambiguousRoles.contains(role) ? .unknown : .none
    }

    struct FocusSnapshot {
        let pid: pid_t
        let bundleID: String?
        let element: AXUIElement?
    }

    /// Pre-captured Accessibility focus and clipboard state taken at `keyDown` so `deliver()`
    /// avoids synchronous AX Mach IPC and `pboard` snapshot XPC on the key-up critical path.
    /// Also supports pre-arming the pasteboard during speculative pre-flush (~0.064 ms key-up dispatch).
    final class PreparedDelivery {
        let trusted: Bool
        let focus: Focus
        let targetSnapshot: FocusSnapshot?
        fileprivate let pasteboardSnapshot: PasteboardSnapshot?
        let initialChangeCount: Int
        fileprivate var armedText: String?
        fileprivate var armedChangeCount: Int?

        fileprivate init(
            trusted: Bool, focus: Focus, targetSnapshot: FocusSnapshot?,
            pasteboardSnapshot: PasteboardSnapshot?, initialChangeCount: Int
        ) {
            self.trusted = trusted
            self.focus = focus
            self.targetSnapshot = targetSnapshot
            self.pasteboardSnapshot = pasteboardSnapshot
            self.initialChangeCount = initialChangeCount
        }
    }

    static func captureFocusSnapshot() -> FocusSnapshot? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let element = AXIsProcessTrusted() ? focusedElement() : nil
        return FocusSnapshot(pid: app.processIdentifier, bundleID: app.bundleIdentifier, element: element)
    }

    static func matchesFocusSnapshot(_ snapshot: FocusSnapshot) -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication,
            app.processIdentifier == snapshot.pid
        else { return false }
        guard let expectedElement = snapshot.element else { return true }
        guard let currentElement = focusedElement() else { return false }
        return CFEqual(expectedElement, currentElement)
    }

    /// Captures AX focus + clipboard snapshot at `keyDown` (off the key-up latency path).
    /// Must be called on the main thread.
    static func prepare(config: Config) -> PreparedDelivery {
        let pasteboard = NSPasteboard.general
        let trusted = AXIsProcessTrusted()
        let snapshot = captureFocusSnapshot()

        let resolvedFocus: Focus
        switch config.paste {
        case .clipboard: resolvedFocus = .none
        case .always: resolvedFocus = .text
        case .auto: resolvedFocus = trusted ? focus(for: snapshot?.element) : .none
        }

        let initialChangeCount = pasteboard.changeCount
        let pbSnapshot: PasteboardSnapshot? =
            (trusted && resolvedFocus == .text && config.restoreClipboard)
            ? PasteboardSnapshot(pasteboard) : nil

        // Warm the cached 'v' keycode off the key-up path as well.
        _ = keyCodeForV()

        return PreparedDelivery(
            trusted: trusted, focus: resolvedFocus, targetSnapshot: snapshot,
            pasteboardSnapshot: pbSnapshot, initialChangeCount: initialChangeCount)
    }

    /// Pre-stages `text` onto the transient pasteboard during a speculative pre-flush while the
    /// hotkey is still held, reducing key-up delivery to a single `CGEvent` Cmd+V (~0.064 ms).
    /// Safe: refuses to overwrite if the clipboard changed externally since `prepare()`.
    @discardableResult
    static func preArm(
        _ text: String, prepared: PreparedDelivery, config: Config, pressReturn: Bool = false
    ) -> Bool {
        guard !text.isEmpty, prepared.trusted, prepared.focus != .none else { return false }
        guard sameFrontmostApp(as: prepared.targetSnapshot) else { return false }

        let pasteboard = NSPasteboard.general
        let currentCount = pasteboard.changeCount
        let untouched = (currentCount == prepared.initialChangeCount)
            || (prepared.armedChangeCount != nil && currentCount == prepared.armedChangeCount)
        guard untouched else { return false }

        let pasted = config.trailingSpace && !pressReturn ? text + " " : text
        if prepared.armedText == pasted, prepared.armedChangeCount == currentCount {
            return true
        }
        write(pasted, to: pasteboard, transient: prepared.pasteboardSnapshot != nil)
        prepared.armedText = pasted
        prepared.armedChangeCount = pasteboard.changeCount
        return true
    }

    /// Restores the snapshotted clipboard if `preArm()` wrote speculative text for a take that was
    /// cancelled (`Esc`), paused, or produced empty text.
    static func disarm(_ prepared: PreparedDelivery?) {
        guard let prepared, let armedCount = prepared.armedChangeCount else { return }
        prepared.armedText = nil
        prepared.armedChangeCount = nil
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount == armedCount else { return }
        if let snapshot = prepared.pasteboardSnapshot {
            snapshot.restore(to: pasteboard)
        }
    }

    /// Pastes or copies `text`. With `pressReturn`, a pasted message is also sent — but only if
    /// focus is still on the captured target app and element (never into a switched app/chat).
    /// When `prepared` was captured at `keyDown` (and optionally pre-armed during speculative flush),
    /// skips redundant AX focus IPC, clipboard snapshotting, and pasteboard writes on key-up.
    static func deliver(
        _ text: String, config: Config, pressReturn: Bool = false,
        targetSnapshot: FocusSnapshot? = nil, prepared: PreparedDelivery? = nil
    ) -> (delivery: Delivery, sent: Bool) {
        let pasteboard = NSPasteboard.general
        let effectiveTarget = targetSnapshot ?? prepared?.targetSnapshot
        let sameApp = prepared != nil && sameFrontmostApp(as: prepared?.targetSnapshot)
        let trusted = sameApp ? prepared!.trusted : AXIsProcessTrusted()

        let focus: Focus
        if sameApp, let prepared {
            focus = prepared.focus
        } else {
            switch config.paste {
            case .clipboard: focus = .none
            case .always: focus = .text
            case .auto: focus = trusted ? self.focus() : .none
            }
        }

        guard trusted, focus != .none else {
            disarm(prepared)
            write(text, to: pasteboard, transient: false)
            return (.copied, false)
        }

        let canSend = pressReturn && (effectiveTarget.map(matchesFocusSnapshot) ?? true)
        if pressReturn && !canSend {
            Log.info("auto-send suppressed: focus moved before paste")
        }

        let restore = focus == .text && config.restoreClipboard
        let pasted = config.trailingSpace && !canSend ? text + " " : text

        // Fast path 1: Pre-Armed clipboard already contains the exact payload (~0.064 ms total!).
        let snapshot: PasteboardSnapshot?
        let changeCount: Int
        if sameApp, let prepared,
            prepared.armedText == pasted,
            let armedCount = prepared.armedChangeCount,
            pasteboard.changeCount == armedCount
        {
            snapshot = restore ? prepared.pasteboardSnapshot : nil
            changeCount = armedCount
            prepared.armedText = nil
            prepared.armedChangeCount = nil
        } else {
            // Fast path 2: Reuse keyDown clipboard snapshot if clipboard wasn't modified mid-take.
            if let prepared, restore,
                (pasteboard.changeCount == prepared.initialChangeCount
                    || (prepared.armedChangeCount != nil && pasteboard.changeCount == prepared.armedChangeCount))
            {
                snapshot = prepared.pasteboardSnapshot
            } else {
                snapshot = restore ? PasteboardSnapshot(pasteboard) : nil
            }
            prepared?.armedText = nil
            prepared?.armedChangeCount = nil
            write(pasted, to: pasteboard, transient: snapshot != nil)
            changeCount = pasteboard.changeCount
        }

        postKey(keyCodeForV(), flags: .maskCommand)
        if canSend {
            let expected = effectiveTarget ?? captureFocusSnapshot()
            // Give the app time to insert the paste; Electron apps handle it asynchronously.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                if let expected, !matchesFocusSnapshot(expected) {
                    Log.info("auto-send suppressed: focus moved before Return")
                    return
                }
                postKey(CGKeyCode(kVK_Return), flags: [])
            }
        }

        if let snapshot {
            // The target app reads the pasteboard asynchronously, so wait before restoring.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard pasteboard.changeCount == changeCount else { return }
                snapshot.restore(to: pasteboard)
            }
            return (.pasted, canSend)
        }
        return (.pastedAndCopied, canSend)
    }

    // MARK: - Accessibility

    private static func sameFrontmostApp(as snapshot: FocusSnapshot?) -> Bool {
        guard let snapshot, let front = NSWorkspace.shared.frontmostApplication else { return false }
        return front.processIdentifier == snapshot.pid
    }

    private static func focus(for element: AXUIElement?) -> Focus {
        guard let element else { return .unknown }
        let role = stringAttribute(element, kAXRoleAttribute) ?? ""
        if textRoles.contains(role) { return .text }

        var settable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success,
            settable.boolValue
        {
            return .text
        }
        return ambiguousRoles.contains(role) ? .unknown : .none
    }

    private static func focusedElement() -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        // Do not let a hung app hold up the paste.
        AXUIElementSetMessagingTimeout(systemWide, 0.3)
        if let element = elementAttribute(systemWide, kAXFocusedUIElementAttribute) { return element }
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.3)
        return elementAttribute(appElement, kAXFocusedUIElementAttribute)
    }

    private static func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success,
            let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return (value as! AXUIElement)
    }

    private static func stringAttribute(_ element: AXUIElement, _ name: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? String
    }

    // MARK: - Pasteboard

    private static func write(_ text: String, to pasteboard: NSPasteboard, transient: Bool) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        if transient {
            // nspasteboard.org marker: clipboard managers skip entries that are about to be replaced.
            pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        }
    }

    fileprivate struct PasteboardSnapshot {
        /// Cap snapshot size so huge images or lazy file promises never stall pasting on the main thread.
        private static let maxTotalBytes = 5 * 1024 * 1024
        private static let allowedTypes: Set<NSPasteboard.PasteboardType> = [
            .string, .rtf, .rtfd, .html, .png, .tiff, .fileURL, .URL,
        ]
        private static let skippedPrefixes = [
            "dyn.",
            "com.apple.pasteboard.promised-",
            "org.nspasteboard.",
        ]

        let items: [[NSPasteboard.PasteboardType: Data]]

        /// Returns nil when the clipboard contains promised/oversized payloads that would stall
        /// synchronous materialization; callers then skip restoration and leave dictation on clipboard.
        init?(_ pasteboard: NSPasteboard) {
            let rawItems = pasteboard.pasteboardItems ?? []
            var totalBytes = 0
            var captured: [[NSPasteboard.PasteboardType: Data]] = []
            captured.reserveCapacity(rawItems.count)

            for item in rawItems {
                // Skip restoring clipboards with lazy file promises to avoid triggering slow exports.
                if item.types.contains(where: { $0.rawValue.hasPrefix("com.apple.pasteboard.promised-") }) {
                    return nil
                }
                var contents: [NSPasteboard.PasteboardType: Data] = [:]
                for type in item.types {
                    let raw = type.rawValue
                    if Self.skippedPrefixes.contains(where: { raw.hasPrefix($0) }) { continue }
                    guard Self.allowedTypes.contains(type) else { continue }
                    if let data = item.data(forType: type) {
                        totalBytes += data.count
                        if totalBytes > Self.maxTotalBytes { return nil }
                        contents[type] = data
                    }
                }
                if !contents.isEmpty { captured.append(contents) }
            }
            self.items = captured
        }

        func restore(to pasteboard: NSPasteboard) {
            pasteboard.clearContents()
            let restored = items.map { contents -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (type, data) in contents { item.setData(data, forType: type) }
                return item
            }
            if !restored.isEmpty { pasteboard.writeObjects(restored) }
        }
    }

    // MARK: - Synthetic keys

    private static func postKey(_ keyCode: CGKeyCode, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .hidSystemState)
        for keyDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: keyDown) else {
                continue
            }
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: HotkeyMonitor.syntheticEventTag)
            event.post(tap: .cghidEventTap)
        }
    }

    /// Cached `keyCodeForV` invalidated automatically when the user switches keyboard layouts.
    private final class KeyCodeVCache: @unchecked Sendable {
        static let shared = KeyCodeVCache()
        private let lock = NSLock()
        private var cached: CGKeyCode?

        private init() {
            let center = CFNotificationCenterGetDistributedCenter()
            let observer = UnsafeRawPointer(Unmanaged.passUnretained(self).toOpaque())
            CFNotificationCenterAddObserver(
                center, observer,
                { _, observer, _, _, _ in
                    guard let observer else { return }
                    let cache = Unmanaged<KeyCodeVCache>.fromOpaque(observer).takeUnretainedValue()
                    cache.invalidate()
                },
                kTISNotifySelectedKeyboardInputSourceChanged,
                nil,
                .deliverImmediately)
        }

        func invalidate() {
            lock.lock()
            cached = nil
            lock.unlock()
        }

        func get() -> CGKeyCode {
            lock.lock()
            if let hit = cached {
                lock.unlock()
                return hit
            }
            lock.unlock()

            let resolved = Inserter.resolveKeyCodeForV()
            lock.lock()
            cached = resolved
            lock.unlock()
            return resolved
        }
    }

    /// The key that produces "v" with ⌘ held in the current layout, so paste works on Dvorak,
    /// AZERTY and layouts like "Dvorak – QWERTY ⌘" that remap only while ⌘ is down.
    /// Cached across takes and refreshed automatically on input-source changes.
    static func keyCodeForV() -> CGKeyCode {
        KeyCodeVCache.shared.get()
    }

    private static func resolveKeyCodeForV() -> CGKeyCode {
        let fallback = CGKeyCode(kVK_ANSI_V)
        let commandState = UInt32((cmdKey >> 8) & 0xFF)
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
            let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return fallback }
        let layoutData = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data

        return layoutData.withUnsafeBytes { bytes -> CGKeyCode in
            guard let layout = bytes.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else {
                return fallback
            }
            for code in 0..<UInt16(128) {
                var deadKeys: UInt32 = 0
                var length = 0
                var characters = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(
                    layout, code, UInt16(kUCKeyActionDown), commandState, UInt32(LMGetKbdType()),
                    OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, characters.count, &length, &characters)
                if status == noErr, length == 1, characters[0] == UniChar(ascii: "v") { return code }
            }
            return fallback
        }
    }
}

extension UniChar {
    fileprivate init(ascii character: Character) {
        self = UniChar(character.asciiValue ?? 0)
    }
}
