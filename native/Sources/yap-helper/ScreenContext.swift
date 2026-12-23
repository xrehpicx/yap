import AppKit
import ApplicationServices

/// Text immediately surrounding the caret (or active selection) in the focused text field,
/// captured at dictation start so inserted text fits naturally into an existing sentence.
struct InsertionContext: Equatable, Sendable {
    /// Bounded tail of text before the caret / selection start (up to ~200 characters).
    var before: String
    /// Bounded head of text after the caret / selection end (up to ~200 characters).
    var after: String

    var isEmpty: Bool { before.isEmpty && after.isEmpty }
}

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

    /// Reads a small window of text before and after the caret (or active selection) in the
    /// focused text field so dictated text can be formatted to fit naturally into an existing
    /// sentence. Never reads `AXSecureTextField` and never logs literal content.
    static func insertionContext(
        of target: NSRunningApplication? = nil,
        focusedElement overrideElement: AXUIElement? = nil,
        timeout: Float = 0.05,
        maxWindow: Int = 200
    ) -> InsertionContext? {
        let app = target ?? NSWorkspace.shared.frontmostApplication
        // Avoid cross-thread AX deadlocks when Yap itself is frontmost: read firstResponder directly.
        if let app, app.processIdentifier == getpid() {
            let readLocal: () -> InsertionContext? = {
                guard let textView = NSApp.keyWindow?.firstResponder as? NSText else { return nil }
                // Never inspect NSSecureTextField editors.
                if let field = (textView as? NSTextView)?.delegate as? NSView,
                    field is NSSecureTextField
                {
                    return nil
                }
                let ns = textView.string as NSString
                let range = textView.selectedRange
                guard range.location != NSNotFound, range.location >= 0,
                    NSMaxRange(range) <= ns.length
                else { return nil }
                let bStart = max(0, range.location - maxWindow)
                let before = sanitizeInsertionSlice(ns.substring(with: NSRange(location: bStart, length: range.location - bStart)))
                let aStart = NSMaxRange(range)
                let aLen = min(maxWindow, ns.length - aStart)
                let after = sanitizeInsertionSlice(ns.substring(with: NSRange(location: aStart, length: aLen)))
                return InsertionContext(before: before, after: after)
            }
            return Thread.isMainThread ? readLocal() : DispatchQueue.main.sync(execute: readLocal)
        }

        guard let app, AXIsProcessTrusted() else { return nil }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, timeout)
        enableElectronAccessibility(app, element: appElement)

        let focused = overrideElement ?? element(appElement, kAXFocusedUIElementAttribute)
        guard let focused else { return nil }
        AXUIElementSetMessagingTimeout(focused, timeout)

        if let ctx = insertionContext(from: focused, maxWindow: maxWindow) {
            return ctx
        }
        // Some web/Electron controls focus an inner static text or group inside a web area whose
        // parent carries the text marker range.
        if let parent = element(focused, kAXParentAttribute) {
            AXUIElementSetMessagingTimeout(parent, timeout)
            if let ctx = insertionContext(from: parent, maxWindow: maxWindow) {
                return ctx
            }
        }
        return nil
    }

    private static func insertionContext(from element: AXUIElement, maxWindow: Int) -> InsertionContext? {
        // Privacy: never inspect password / secure fields.
        if string(element, kAXSubroleAttribute) == "AXSecureTextField" { return nil }
        let role = string(element, kAXRoleAttribute) ?? ""
        guard isLikelyEditableTextElement(element, role: role) else { return nil }

        // 1) Standard AppKit / Chromium AXSelectedTextRange path (fast bounded slice via AXStringForRange).
        var rangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
            let rangeRef, CFGetTypeID(rangeRef) == AXValueGetTypeID()
        {
            var sel = CFRange(location: 0, length: 0)
            if AXValueGetValue(rangeRef as! AXValue, .cfRange, &sel),
                sel.location >= 0, sel.length >= 0
            {
                let totalChars: Int? = {
                    var countRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success,
                        let num = countRef as? NSNumber
                    {
                        return max(0, num.intValue)
                    }
                    return nil
                }()

                let bStart = max(0, sel.location - maxWindow)
                let bLen = sel.location - bStart
                let aStart = sel.location + sel.length
                let aLen = totalChars.map { max(0, min(maxWindow, $0 - aStart)) } ?? maxWindow

                let beforeStr: String? = bLen == 0 ? "" : stringForCFRange(element, location: bStart, length: bLen)
                let afterStr: String? = aLen == 0 ? "" : stringForCFRange(element, location: aStart, length: aLen)

                if let beforeStr, let afterStr {
                    return InsertionContext(
                        before: sanitizeInsertionSlice(beforeStr),
                        after: sanitizeInsertionSlice(afterStr))
                }

                // Fallback: read AXValue when bounded and slice UTF-16 around [sel.location, sel.location + sel.length].
                if (totalChars ?? 0) <= 200_000, let full = string(element, kAXValueAttribute) {
                    let ns = full as NSString
                    if sel.location <= ns.length {
                        let clampedEnd = min(ns.length, sel.location + sel.length)
                        let s0 = max(0, sel.location - maxWindow)
                        let before = sanitizeInsertionSlice(ns.substring(with: NSRange(location: s0, length: sel.location - s0)))
                        let afterLen = min(maxWindow, ns.length - clampedEnd)
                        let after = sanitizeInsertionSlice(ns.substring(with: NSRange(location: clampedEnd, length: afterLen)))
                        return InsertionContext(before: before, after: after)
                    }
                }
            }
        }

        // 2) WebKit / Safari / Chromium / Electron contenteditable path via AXSelectedTextMarkerRange.
        var selMarkerRange: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXSelectedTextMarkerRange" as CFString, &selMarkerRange) == .success,
            let selMarkerRange
        {
            var fullMarkerRange: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(
                element, "AXTextMarkerRangeForUIElement" as CFString, element, &fullMarkerRange) == .success,
                let fullMarkerRange
            {
                var selStart: CFTypeRef?
                var selEnd: CFTypeRef?
                var fullStart: CFTypeRef?
                var fullEnd: CFTypeRef?
                let ok1 = AXUIElementCopyParameterizedAttributeValue(
                    element, "AXStartTextMarkerForTextMarkerRange" as CFString, selMarkerRange, &selStart) == .success
                let ok2 = AXUIElementCopyParameterizedAttributeValue(
                    element, "AXEndTextMarkerForTextMarkerRange" as CFString, selMarkerRange, &selEnd) == .success
                let ok3 = AXUIElementCopyParameterizedAttributeValue(
                    element, "AXStartTextMarkerForTextMarkerRange" as CFString, fullMarkerRange, &fullStart) == .success
                let ok4 = AXUIElementCopyParameterizedAttributeValue(
                    element, "AXEndTextMarkerForTextMarkerRange" as CFString, fullMarkerRange, &fullEnd) == .success

                if ok1, ok2, ok3, ok4,
                    let selStart, let selEnd, let fullStart, let fullEnd
                {
                    let beforeText = stringBetweenTextMarkers(element, start: fullStart, end: selStart)
                    let afterText = stringBetweenTextMarkers(element, start: selEnd, end: fullEnd)
                    if let beforeText, let afterText {
                        return InsertionContext(
                            before: sanitizeInsertionSlice(String(beforeText.suffix(maxWindow))),
                            after: sanitizeInsertionSlice(String(afterText.prefix(maxWindow))))
                    }
                }
            }
        }

        return nil
    }

    struct CaretSnapshot: Equatable, Sendable {
        let selectionLength: Int
        let textBeforeCaret: String
        let fieldText: String?
        /// UTF-16 position, only when this element provides a numeric selection range.
        var selectionLocation: Int? = nil
    }

    /// Reads the exact caret selection length and trailing characters immediately before the caret
    /// for Live Dictation's Return Safety Check (works on AppKit, Chromium/Electron, and WebKit).
    static func caretSnapshot(
        of element: AXUIElement,
        pid: pid_t,
        timeout: Float = 0.12,
        maxBeforeChars: Int = 128
    ) -> CaretSnapshot? {
        if pid == getpid() {
            let readLocal: () -> CaretSnapshot? = {
                guard let textView = NSApp.keyWindow?.firstResponder as? NSText else { return nil }
                if let field = (textView as? NSTextView)?.delegate as? NSView,
                    field is NSSecureTextField
                {
                    return nil
                }
                let full = textView.string
                let ns = full as NSString
                let range = textView.selectedRange
                guard range.location != NSNotFound, range.location >= 0,
                    NSMaxRange(range) <= ns.length
                else { return nil }
                let bStart = max(0, range.location - maxBeforeChars)
                let before = sanitizeInsertionSlice(
                    ns.substring(with: NSRange(location: bStart, length: range.location - bStart)))
                return CaretSnapshot(
                    selectionLength: range.length,
                    textBeforeCaret: before,
                    fieldText: sanitizeInsertionSlice(full)
                )
            }
            return Thread.isMainThread ? readLocal() : DispatchQueue.main.sync(execute: readLocal)
        }

        guard AXIsProcessTrusted() else { return nil }
        AXUIElementSetMessagingTimeout(element, timeout)
        if let snap = caretSnapshotFromAX(element, maxBeforeChars: maxBeforeChars) {
            return snap
        }
        if let parent = self.element(element, kAXParentAttribute) {
            AXUIElementSetMessagingTimeout(parent, timeout)
            if let snap = caretSnapshotFromAX(parent, maxBeforeChars: maxBeforeChars) {
                return snap
            }
        }
        return nil
    }

    /// Reads a bounded snapshot of text currently inside `element` (for Detached smart clipboard
    /// checking whether the already-typed prefix is still intact in the origin field).
    static func readFieldText(of element: AXUIElement, pid: pid_t, timeout: Float = 0.12) -> String? {
        if let snap = caretSnapshot(of: element, pid: pid, timeout: timeout, maxBeforeChars: 256) {
            return snap.fieldText ?? snap.textBeforeCaret
        }
        guard AXIsProcessTrusted() else { return nil }
        AXUIElementSetMessagingTimeout(element, timeout)
        if string(element, kAXSubroleAttribute) == "AXSecureTextField" { return nil }
        if let val = string(element, kAXValueAttribute) {
            return sanitizeInsertionSlice(String(val.suffix(20_000)))
        }
        return nil
    }

    private static func caretSnapshotFromAX(_ element: AXUIElement, maxBeforeChars: Int) -> CaretSnapshot? {
        if string(element, kAXSubroleAttribute) == "AXSecureTextField" { return nil }
        let role = string(element, kAXRoleAttribute) ?? ""
        guard isLikelyEditableTextElement(element, role: role) else { return nil }

        // 1) Standard AppKit / Chromium AXSelectedTextRange path.
        var rangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
            let rangeRef, CFGetTypeID(rangeRef) == AXValueGetTypeID()
        {
            var sel = CFRange(location: 0, length: 0)
            if AXValueGetValue(rangeRef as! AXValue, .cfRange, &sel),
                sel.location >= 0, sel.length >= 0
            {
                let totalChars: Int? = {
                    var countRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success,
                        let num = countRef as? NSNumber
                    {
                        return max(0, num.intValue)
                    }
                    return nil
                }()

                let bStart = max(0, sel.location - maxBeforeChars)
                let bLen = sel.location - bStart
                let beforeStr: String? = bLen == 0 ? "" : stringForCFRange(element, location: bStart, length: bLen)
                if let beforeStr {
                    let sanitizedBefore = sanitizeInsertionSlice(beforeStr)
                    let fullValue: String? = (totalChars ?? 0) <= 50_000
                        ? string(element, kAXValueAttribute).map(sanitizeInsertionSlice)
                        : nil
                    return CaretSnapshot(
                        selectionLength: sel.length,
                        textBeforeCaret: sanitizedBefore,
                        fieldText: fullValue ?? sanitizedBefore, selectionLocation: sel.location
                    )
                }

                if (totalChars ?? 0) <= 200_000, let full = string(element, kAXValueAttribute) {
                    let ns = full as NSString
                    if sel.location <= ns.length {
                        let s0 = max(0, sel.location - maxBeforeChars)
                        let before = sanitizeInsertionSlice(
                            ns.substring(with: NSRange(location: s0, length: sel.location - s0)))
                        return CaretSnapshot(
                            selectionLength: sel.length,
                            textBeforeCaret: before,
                            fieldText: sanitizeInsertionSlice(full), selectionLocation: sel.location
                        )
                    }
                }
            }
        }

        // 2) WebKit / Safari / Chromium / Electron contenteditable path via AXSelectedTextMarkerRange.
        var selMarkerRange: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXSelectedTextMarkerRange" as CFString, &selMarkerRange) == .success,
            let selMarkerRange
        {
            var fullMarkerRange: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(
                element, "AXTextMarkerRangeForUIElement" as CFString, element, &fullMarkerRange) == .success,
                let fullMarkerRange
            {
                var selStart: CFTypeRef?
                var selEnd: CFTypeRef?
                var fullStart: CFTypeRef?
                var fullEnd: CFTypeRef?
                let ok1 = AXUIElementCopyParameterizedAttributeValue(
                    element, "AXStartTextMarkerForTextMarkerRange" as CFString, selMarkerRange, &selStart) == .success
                let ok2 = AXUIElementCopyParameterizedAttributeValue(
                    element, "AXEndTextMarkerForTextMarkerRange" as CFString, selMarkerRange, &selEnd) == .success
                let ok3 = AXUIElementCopyParameterizedAttributeValue(
                    element, "AXStartTextMarkerForTextMarkerRange" as CFString, fullMarkerRange, &fullStart) == .success
                let ok4 = AXUIElementCopyParameterizedAttributeValue(
                    element, "AXEndTextMarkerForTextMarkerRange" as CFString, fullMarkerRange, &fullEnd) == .success

                if ok1, ok2, ok3, ok4,
                    let selStart, let selEnd, let fullStart, let fullEnd
                {
                    let selLen: Int
                    if CFEqual(selStart, selEnd) {
                        selLen = 0
                    } else {
                        var selectedRef: CFTypeRef?
                        if AXUIElementCopyParameterizedAttributeValue(
                            element, "AXStringForTextMarkerRange" as CFString, selMarkerRange, &selectedRef) == .success,
                            let selectedStr = selectedRef as? String
                        {
                            selLen = max(1, selectedStr.count)
                        } else {
                            selLen = 1
                        }
                    }
                    if let beforeText = stringBetweenTextMarkers(element, start: fullStart, end: selStart) {
                        let sanitizedBefore = sanitizeInsertionSlice(String(beforeText.suffix(maxBeforeChars)))
                        let fullText = stringBetweenTextMarkers(element, start: fullStart, end: fullEnd)
                            .map { sanitizeInsertionSlice(String($0.suffix(20_000))) }
                        return CaretSnapshot(
                            selectionLength: selLen,
                            textBeforeCaret: sanitizedBefore,
                            fieldText: fullText ?? sanitizedBefore
                        )
                    }
                }
            }
        }

        return nil
    }

    private static func isLikelyEditableTextElement(_ element: AXUIElement, role: String) -> Bool {
        if role == kAXTextFieldRole || role == kAXTextAreaRole || role == kAXComboBoxRole || role == "AXSearchField" {
            return true
        }
        var settable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success,
            settable.boolValue
        {
            return true
        }
        if AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success,
            settable.boolValue
        {
            return true
        }
        var editableRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXEditable" as CFString, &editableRef) == .success,
            (editableRef as? Bool) == true
        {
            return true
        }
        return role == "AXWebArea"
    }

    static func stringForCFRange(_ element: AXUIElement, location: Int, length: Int) -> String? {
        guard location >= 0, length >= 0 else { return nil }
        if length == 0 { return "" }
        var range = CFRange(location: location, length: length)
        guard let axRange = AXValueCreate(.cfRange, &range) else { return nil }
        var textRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXStringForRangeParameterizedAttribute as CFString, axRange, &textRef) == .success,
            let str = textRef as? String
        else { return nil }
        return str
    }

    private static func stringBetweenTextMarkers(
        _ element: AXUIElement, start: CFTypeRef, end: CFTypeRef
    ) -> String? {
        let pair: CFArray = [start, end] as CFArray
        var markerRange: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, "AXTextMarkerRangeForUnorderedTextMarkers" as CFString, pair, &markerRange) == .success,
            let markerRange
        else { return nil }
        var textRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, "AXStringForTextMarkerRange" as CFString, markerRange, &textRef) == .success
        else { return nil }
        return (textRef as? String) ?? ""
    }

    private static func sanitizeInsertionSlice(_ raw: String) -> String {
        // Strip Unicode object-replacement characters (inline images/attachments) and normalize NBSP.
        raw.replacingOccurrences(of: "\u{FFFC}", with: "")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    /// One element's answers, so that how a selection is read can be tested without another app.
    struct SelectionReader {
        typealias Answer = (error: AXError, value: CFTypeRef?)
        var attribute: (String) -> Answer
        var parameterized: (String, CFTypeRef) -> Answer

        /// Asks `element` itself. No one answer may take longer than `timeout`, and none is waited
        /// for once `budget` seconds have gone by.
        static func live(_ element: AXUIElement, timeout: Float = 0.35, budget: TimeInterval = 0.7) -> SelectionReader {
            AXUIElementSetMessagingTimeout(element, timeout)
            let deadline = ProcessInfo.processInfo.systemUptime + budget
            func ask(_ copy: (inout CFTypeRef?) -> AXError) -> Answer {
                guard ProcessInfo.processInfo.systemUptime < deadline else { return (.cannotComplete, nil) }
                var value: CFTypeRef?
                let error = copy(&value)
                return (error, error == .success ? value : nil)
            }
            return SelectionReader(
                attribute: { name in ask { AXUIElementCopyAttributeValue(element, name as CFString, &$0) } },
                parameterized: { name, parameter in
                    ask { AXUIElementCopyParameterizedAttributeValue(element, name as CFString, parameter, &$0) }
                })
        }
    }

    /// The start of a selection. `clipped` when more than `text` was selected.
    struct SelectionPrefix: Equatable, Sendable {
        var text: String
        var clipped: Bool
    }

    /// The app failed to answer, or the element is a password field: whether there is a selection, or
    /// whether it may be read, is not known.
    struct SelectionUnreadable: Error {}

    /// A selection that can only be read whole is read only if it is known to be no longer than this.
    static let maxWholeSelection = 100_000

    /// The first `maxLength` UTF-16 units selected in one element, untrimmed; nil when nothing is.
    /// The range is asked for first, so a selection of any size costs no more than its start. An
    /// element that cannot read part of its selection is asked for all of it only once it has said how
    /// much that can be; one that will not say is not read. The next way to the text is tried only when
    /// the element does not have the one before it: a question that failed ends it, by throwing.
    static func selectedPrefix(_ reader: SelectionReader, maxLength: Int) throws -> SelectionPrefix? {
        /// The answer, or nil when the element has no such thing.
        func found(_ answer: SelectionReader.Answer) throws -> CFTypeRef? {
            switch answer.error {
            case .success where answer.value != nil: return answer.value
            case .noValue, .attributeUnsupported, .parameterizedAttributeUnsupported, .notImplemented: return nil
            default: throw SelectionUnreadable()
            }
        }

        // Never read password / secure fields, nor one that may be: the question failed.
        let subrole = reader.attribute(kAXSubroleAttribute)
        guard isAnswered(subrole), subrole.value as? String != "AXSecureTextField" else { throw SelectionUnreadable() }

        /// Whether text of this length may be read whole. One that is not known may not.
        func isReadable(_ length: SelectionReader.Answer) throws -> Bool {
            guard let length = try found(length) as? Int else { return false }
            return length > 0 && length <= maxWholeSelection
        }

        var range = CFRange(location: 0, length: 0)
        if let value = try found(reader.attribute(kAXSelectedTextRangeAttribute)), CFGetTypeID(value) == AXValueGetTypeID(),
            AXValueGetValue(value as! AXValue, .cfRange, &range)
        {
            guard range.length > 0 else { return nil }
            var start = CFRange(location: range.location, length: min(range.length, maxLength))
            if range.location >= 0, let parameter = AXValueCreate(.cfRange, &start) {
                let read = try found(reader.parameterized(kAXStringForRangeParameterizedAttribute, parameter))
                if let text = read as? String, !text.isEmpty {
                    return prefix(of: text, maxLength: maxLength, clipped: range.length > maxLength)
                }
            }
            guard range.length <= maxWholeSelection else { return nil }
        }

        // Web pages describe a selection by markers, which can say how long it is.
        if let markerRange = try found(reader.attribute("AXSelectedTextMarkerRange")) {
            guard try isReadable(reader.parameterized("AXLengthForTextMarkerRange", markerRange)) else { return nil }
            let marked = try found(reader.parameterized("AXStringForTextMarkerRange", markerRange))
            if let text = marked as? String, !text.isEmpty { return prefix(of: text, maxLength: maxLength) }
        }

        // Nothing says how long this selection is, but it cannot be longer than all the text there.
        guard try isReadable(reader.attribute(kAXNumberOfCharactersAttribute)) else { return nil }
        guard let text = try found(reader.attribute(kAXSelectedTextAttribute)) as? String, !text.isEmpty else { return nil }
        return prefix(of: text, maxLength: maxLength)
    }

    private static func prefix(of text: String, maxLength: Int, clipped: Bool = false) -> SelectionPrefix {
        let units = text as NSString
        guard units.length > maxLength else { return SelectionPrefix(text: text, clipped: clipped) }
        return SelectionPrefix(text: units.substring(to: maxLength), clipped: true)
    }

    /// All that is selected in this one element, however long. Trimmed; nil when nothing is.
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
    /// of view. Safe to call off the main thread. Without `includeFocusedField` nothing is read of
    /// what is being typed into, wherever in the window it turns up.
    static func visibleText(
        of target: NSRunningApplication? = nil, budget: TimeInterval = 0.15, maxCharacters: Int = 40_000,
        includeFocusedField: Bool = true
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

        // Left out: the focused element, and a field it is a part of.
        var withheld: [AXUIElement] = []
        if !includeFocusedField {
            var answer: CFTypeRef?
            let error = AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &answer)
            // Not knowing which field that is, none of the window can be read without the risk.
            guard [.success, .noValue, .attributeUnsupported].contains(error) else { return [] }
            if error == .success, let answer, CFGetTypeID(answer) == AXUIElementGetTypeID() {
                var current: AXUIElement? = (answer as! AXUIElement)
                while let next = current, withheld.count < 4 {
                    withheld.append(next)
                    current = element(next, kAXParentAttribute)
                }
                let fields = [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole, "AXSearchField"]
                withheld = withheld.enumerated().filter { index, item in
                    let role = string(item, kAXRoleAttribute) ?? ""
                    return index == 0 ? role != "AXWebArea" : fields.contains(role)
                }.map(\.element)
            }
        }

        // What the user is typing into, and what surrounds the cursor, matters most.
        // Never read secure password fields (`AXSecureTextField`).
        if includeFocusedField, let focused = element(appElement, kAXFocusedUIElementAttribute),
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
            if withheld.contains(where: { CFEqual($0, current) }) { continue }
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
            // Not with a field to leave out: the page's text has what was typed into it.
            if role == "AXWebArea", withheld.isEmpty, let page = pageText(current) {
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

    private static let chromiumOrElectronBundlePrefixes: [String] = [
        "com.google.Chrome",
        "company.thebrowser.",      // Arc, Dia
        "com.brave.",
        "com.microsoft.edgemac",
        "com.vivaldi.",
        "com.operasoftware.",
        "org.chromium.",
        "ai.perplexity.comet",
        "com.ardia.",
        "app.ardia.",
        "com.t3tools.",
        "com.tinyspeck.",           // Slack
        "com.hnc.Discord",
        "notion.id",
        "net.whatsapp.",
        "com.anthropic.claudefordesktop",
        "com.openai.chat",
        "com.linear",
        "md.obsidian",
        "com.microsoft.VSCode",
        "com.todesktop.",           // Cursor, Linear desktop, etc.
        "com.exafunction.windsurf",
    ]

    static func isElectronOrChromium(bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return chromiumOrElectronBundlePrefixes.contains(where: { bundleID.hasPrefix($0) })
    }

    static func isElectronOrChromium(_ app: NSRunningApplication) -> Bool {
        if isElectronOrChromium(bundleID: app.bundleIdentifier) {
            return true
        }
        guard let bundle = app.bundleURL else { return false }
        let frameworks = [
            "Contents/Frameworks/Electron Framework.framework",
            "Contents/Frameworks/Chromium Embedded Framework.framework",
            "Contents/Frameworks/Google Chrome Framework.framework",
            "Contents/Frameworks/Brave Browser Framework.framework",
            "Contents/Frameworks/Arc Framework.framework",
            "Contents/Frameworks/Microsoft Edge Framework.framework",
        ]
        return frameworks.contains {
            FileManager.default.fileExists(atPath: bundle.appendingPathComponent($0).path)
        }
    }

    static func isElectronOrChromium(pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return isElectronOrChromium(app)
    }

    static func forgetTerminated(pid: pid_t) {
        lock.lock()
        enabledElectronApps.remove(pid)
        lock.unlock()
    }

    /// Asks an Electron or Chromium app (Chrome, Arc, Ardia, Brave, T3 Code, Slack, Discord,
    /// Notion, WhatsApp…) to expose its accessibility tree by setting BOTH
    /// `AXManualAccessibility` and `AXEnhancedUserInterface` once per process.
    /// Used by screen context, edit learning, and live typing bounds tracking.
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
        guard !enabledElectronApps.contains(app.processIdentifier), isElectronOrChromium(app) else { return }
        AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(element, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        enabledElectronApps.insert(app.processIdentifier)
    }

    // MARK: - Accessibility helpers

    /// Several attributes in one round trip to the other app. Missing ones are nil.
    static func attributes(_ element: AXUIElement, _ names: [String]) -> [Any?] {
        answers(element, names).map(\.value)
    }

    /// The same, each with why it is missing. When the app does not answer at all, that is why for
    /// every one of them.
    static func answers(_ element: AXUIElement, _ names: [String]) -> [SelectionReader.Answer] {
        var values: CFArray?
        let error = AXUIElementCopyMultipleAttributeValues(
            element, names as CFArray, AXCopyMultipleAttributeOptions(), &values)
        guard error == .success, let array = values as? [Any], array.count == names.count else {
            return Array(repeating: (error == .success ? .failure : error, nil), count: names.count)
        }
        return array.map { item in
            let value = item as CFTypeRef
            // Missing attributes come back as AXValues holding an error.
            guard CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError else {
                return (.success, value)
            }
            var missing = AXError.failure
            guard AXValueGetValue(value as! AXValue, .axError, &missing), missing != .success else {
                return (.failure, nil)
            }
            return (missing, nil)
        }
    }

    /// Whether the app said what the attribute is, or that there is none. Anything else, such as a
    /// question that timed out, leaves it unknown.
    static func isAnswered(_ answer: SelectionReader.Answer) -> Bool {
        switch answer.error {
        case .success: return answer.value != nil
        case .noValue, .attributeUnsupported: return true
        default: return false
        }
    }

    static func attribute(_ element: AXUIElement, _ name: String) -> Any? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    static func element(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value as CFTypeRef) == AXUIElementGetTypeID() else {
            return nil
        }
        return (value as! AXUIElement)
    }

    static func string(_ element: AXUIElement, _ name: String) -> String? {
        attribute(element, name) as? String
    }

    /// Screen rectangle from AX position and size values.
    static func frame(position: Any?, size: Any?) -> CGRect? {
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
