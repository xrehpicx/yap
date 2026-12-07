import AppKit
import ApplicationServices

/// Reads the text visible in the frontmost window through the Accessibility API, so the words
/// on screen can guide transcription. Text stays in memory and is never logged or stored.
enum ScreenContext {
    private static let textRoles: Set<String> = [
        kAXStaticTextRole, kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole, "AXSearchField", "AXHeading",
        "AXLink", kAXCellRole,
    ]
    /// No single element may crowd out the rest of the screen.
    private static let maxElementCharacters = 4_000
    /// A whole web page or chat, read in one call; chats keep their newest text at the end.
    private static let maxWebAreaCharacters = 16_000

    /// Electron apps build their accessibility tree only when asked to, once per process.
    private static var enabledElectronApps: Set<pid_t> = []
    private static let lock = NSLock()

    /// Apps where Markdown inline backticks (`Transcriber.swift`, `.env`, `snake_case`) are
    /// rendered as Markdown rather than interpreted as shell command substitution or raw source code.
    /// Shells (Terminal, iTerm, Ghostty, Warp), raw code editors, browsers (plain forms/Gmail),
    /// and plain-text chat/email/notes apps stay literal plain text.
    private static let markdownCodeApps: Set<String> = [
        "com.t3tools.t3code",
        "com.anthropic.claudefordesktop",
        "com.openai.chat",
        "com.tinyspeck.slackmacgap",
        "com.hnc.Discord",
        "com.linear",
        "notion.id",
        "md.obsidian",
    ]

    static func supportsInlineCode(bundleIdentifier: String?) -> Bool {
        guard let id = bundleIdentifier, !id.isEmpty else { return false }
        return markdownCodeApps.contains(id)
    }

    /// Returns the currently selected text in the frontmost application (including Yap itself)
    /// without touching the user's clipboard. Returns `nil` when nothing is selected or when focus
    /// is inside a password field (`AXSecureTextField`).
    static func selectedText(of target: NSRunningApplication? = nil, timeout: Float = 0.08) -> String? {
        let app = target ?? NSWorkspace.shared.frontmostApplication
        // Avoid cross-thread AX deadlocks when Yap itself is frontmost: read firstResponder directly.
        if let app, app.processIdentifier == getpid() {
            let readLocal: () -> String? = {
                guard let textView = NSApp.keyWindow?.firstResponder as? NSText else { return nil }
                let range = textView.selectedRange
                guard range.length > 0 else { return nil }
                let ns = textView.string as NSString
                guard NSMaxRange(range) <= ns.length else { return nil }
                let raw = ns.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
                return raw.isEmpty ? nil : raw
            }
            return Thread.isMainThread ? readLocal() : DispatchQueue.main.sync(execute: readLocal)
        }

        guard let app else { return nil }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, timeout)
        enableElectronAccessibility(app, element: appElement)

        if let focused = element(appElement, kAXFocusedUIElementAttribute) {
            if let text = selectedText(from: focused) {
                return text
            }
            // Some browsers / Electron surfaces focus a child control inside a web area whose
            // parent or ancestor holds the text marker selection.
            if let parent = element(focused, kAXParentAttribute), let text = selectedText(from: parent) {
                return text
            }
        }
        if let window = element(appElement, kAXFocusedWindowAttribute) ?? element(appElement, kAXMainWindowAttribute),
            let text = selectedText(from: window)
        {
            return text
        }
        return nil
    }

    private static func selectedText(from element: AXUIElement) -> String? {
        // Never read password / secure fields.
        if string(element, kAXSubroleAttribute) == "AXSecureTextField" { return nil }

        if let direct = string(element, kAXSelectedTextAttribute)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !direct.isEmpty
        {
            return direct
        }

        // Safari / WebKit / WKWebView / Chromium web areas often expose AXSelectedTextMarkerRange.
        var markerRange: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXSelectedTextMarkerRange" as CFString, &markerRange) == .success,
            let markerRange
        {
            var markedText: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(
                element, "AXStringForTextMarkerRange" as CFString, markerRange, &markedText) == .success,
                let raw = (markedText as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                !raw.isEmpty
            {
                return raw
            }
        }

        // AppKit / Chromium text inputs that expose AXSelectedTextRange + AXStringForRange.
        var charRange: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &charRange) == .success,
            let charRange
        {
            var cfRange = CFRange(location: 0, length: 0)
            if CFGetTypeID(charRange) == AXValueGetTypeID(),
                AXValueGetValue(charRange as! AXValue, .cfRange, &cfRange),
                cfRange.length > 0
            {
                var rangedText: CFTypeRef?
                if AXUIElementCopyParameterizedAttributeValue(
                    element, kAXStringForRangeParameterizedAttribute as CFString, charRange, &rangedText) == .success,
                    let raw = (rangedText as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !raw.isEmpty
                {
                    return raw
                }
            }
        }

        return nil
    }

    /// Visible text of the frontmost window, gathered within `budget` seconds: first the element
    /// being typed into, then everything on screen in the window, skipping content scrolled out
    /// of view. Safe to call off the main thread.
    static func visibleText(
        of target: NSRunningApplication? = nil, budget: TimeInterval = 0.15, maxCharacters: Int = 40_000
    ) -> [String] {
        let deadline = Date().addingTimeInterval(budget)
        guard let app = target ?? NSWorkspace.shared.frontmostApplication,
            app.bundleIdentifier != Bundle.main.bundleIdentifier
        else { return [] }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.05)
        enableElectronAccessibility(app, element: appElement)

        var texts: [String] = []
        var characters = 0
        func add(_ text: String?) {
            guard let text, !text.isEmpty, characters < maxCharacters else { return }
            let clipped = String(text.prefix(maxCharacters - characters))
            texts.append(clipped)
            characters += clipped.count
        }

        // What the user is typing into, and what surrounds the cursor, matters most.
        // Never read secure password fields (`AXSecureTextField`).
        if let focused = element(appElement, kAXFocusedUIElementAttribute),
            string(focused, kAXSubroleAttribute) != "AXSecureTextField"
        {
            add(text(of: focused, role: string(focused, kAXRoleAttribute) ?? "", value: string(focused, kAXValueAttribute)))
        }

        guard let window = element(appElement, kAXFocusedWindowAttribute) ?? element(appElement, kAXMainWindowAttribute)
        else { return texts }
        add(string(window, kAXTitleAttribute))
        let bounds = frame(position: attribute(window, kAXPositionAttribute), size: attribute(window, kAXSizeAttribute))

        // Breadth first, so a deep tree cannot use up the budget before the visible content.
        var queue = [window]
        var index = 0
        while index < queue.count, index < 4000, characters < maxCharacters, Date() < deadline {
            let current = queue[index]
            index += 1
            let values = attributes(
                current,
                [kAXRoleAttribute, kAXSubroleAttribute, kAXValueAttribute, kAXTitleAttribute, kAXChildrenAttribute,
                    kAXPositionAttribute, kAXSizeAttribute])
            // Never read password / secure fields anywhere in the accessibility tree.
            if (values[1] as? String) == "AXSecureTextField" { continue }
            // Content scrolled out of view (older messages, the rest of a long page) is skipped
            // along with everything inside it.
            if let bounds, let rect = frame(position: values[5], size: values[6]), !rect.isEmpty,
                !rect.intersects(bounds)
            {
                continue
            }
            let role = values[0] as? String ?? ""
            // Browsers, Electron apps and web views can hand over a whole page in one call,
            // which is far faster than visiting its hundreds of elements one by one.
            if role == "AXWebArea", let page = pageText(current) {
                add(page)
                continue
            }
            if textRoles.contains(role) {
                add(text(of: current, role: role, value: values[2] as? String) ?? values[3] as? String)
            }
            if let children = values[4] as? [AXUIElement] { queue.append(contentsOf: children) }
        }
        return texts
    }

    /// Wakes the accessibility tree of an app that just came to the front, so its text is ready
    /// by the time the user dictates. Browsers and Electron apps build the tree lazily.
    static func warmUp(_ app: NSRunningApplication) {
        guard app.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.05)
        enableElectronAccessibility(app, element: appElement)
        if let window = element(appElement, kAXFocusedWindowAttribute) {
            _ = attribute(window, kAXChildrenAttribute)
        }
    }

    /// The text of one element. For long text such as a code editor or terminal, only the part
    /// on screen: the visible range when the app reports it, otherwise the end, where terminals
    /// and chats keep their newest text.
    private static func text(of element: AXUIElement, role: String, value: String?) -> String? {
        if role == kAXTextAreaRole, let visible = visibleString(element) { return visible }
        guard let value else { return nil }
        guard value.count > maxElementCharacters else { return value }
        return role == kAXTextAreaRole
            ? String(value.suffix(maxElementCharacters)) : String(value.prefix(maxElementCharacters))
    }

    private static func pageText(_ webArea: AXUIElement) -> String? {
        var range: CFTypeRef?
        guard
            AXUIElementCopyParameterizedAttributeValue(
                webArea, "AXTextMarkerRangeForUIElement" as CFString, webArea, &range) == .success,
            let range
        else { return nil }
        var text: CFTypeRef?
        guard
            AXUIElementCopyParameterizedAttributeValue(webArea, "AXStringForTextMarkerRange" as CFString, range, &text)
                == .success,
            let page = text as? String, !page.isEmpty
        else { return nil }
        return String(page.suffix(maxWebAreaCharacters))
    }

    private static func visibleString(_ element: AXUIElement) -> String? {
        var rangeValue: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(element, kAXVisibleCharacterRangeAttribute as CFString, &rangeValue) == .success,
            let rangeValue
        else { return nil }
        var text: CFTypeRef?
        guard
            AXUIElementCopyParameterizedAttributeValue(
                element, kAXStringForRangeParameterizedAttribute as CFString, rangeValue, &text) == .success
        else { return nil }
        return (text as? String).map { String($0.suffix(maxElementCharacters)) }
    }

    private static func isElectron(_ app: NSRunningApplication) -> Bool {
        guard let bundle = app.bundleURL else { return false }
        let framework = bundle.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
        return FileManager.default.fileExists(atPath: framework.path)
    }

    static func forgetTerminated(pid: pid_t) {
        lock.lock()
        enabledElectronApps.remove(pid)
        lock.unlock()
    }

    /// Asks an Electron app (T3 Code, Slack, Notion…) to build its accessibility tree, once per process.
    /// Used by edit learning even when screen context is off.
    static func enableElectronAccessibility(pid: pid_t) {
        lock.lock()
        let done = enabledElectronApps.contains(pid)
        lock.unlock()
        guard !done, let app = NSRunningApplication(processIdentifier: pid) else { return }
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.2)
        enableElectronAccessibility(app, element: element)
    }

    private static func enableElectronAccessibility(_ app: NSRunningApplication, element: AXUIElement) {
        lock.lock()
        defer { lock.unlock() }
        guard !enabledElectronApps.contains(app.processIdentifier), isElectron(app) else { return }
        AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        enabledElectronApps.insert(app.processIdentifier)
    }

    // MARK: - Accessibility helpers

    /// Several attributes in one round trip to the other app. Missing ones are nil.
    private static func attributes(_ element: AXUIElement, _ names: [String]) -> [Any?] {
        var values: CFArray?
        guard
            AXUIElementCopyMultipleAttributeValues(element, names as CFArray, AXCopyMultipleAttributeOptions(), &values)
                == .success,
            let array = values as? [Any]
        else { return Array(repeating: nil, count: names.count) }
        return array.map { value in
            // Missing attributes come back as AXValues holding an error.
            if CFGetTypeID(value as CFTypeRef) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError {
                return nil
            }
            return value
        }
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> Any? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func element(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value as CFTypeRef) == AXUIElementGetTypeID() else {
            return nil
        }
        return (value as! AXUIElement)
    }

    private static func string(_ element: AXUIElement, _ name: String) -> String? {
        attribute(element, name) as? String
    }

    /// Screen rectangle from AX position and size values.
    private static func frame(position: Any?, size: Any?) -> CGRect? {
        guard let position, let size, CFGetTypeID(position as CFTypeRef) == AXValueGetTypeID(),
            CFGetTypeID(size as CFTypeRef) == AXValueGetTypeID()
        else { return nil }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
            AXValueGetValue(size as! AXValue, .cgSize, &extent)
        else { return nil }
        return CGRect(origin: origin, size: extent)
    }
}
