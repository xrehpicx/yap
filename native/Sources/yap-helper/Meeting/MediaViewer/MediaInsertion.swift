import AppKit
import ApplicationServices

// MARK: - "Insert in Notes": putting words back where the user was typing

/// What is known about the text field the user was in when the viewer opened. Every fact is read
/// again each time it matters: the app may have quit, or the field may have closed.
struct MediaInsertionSignals: Equatable {
    var accessibilityTrusted = false
    /// The app's own name, as the Finder and the Dock have it.
    var appName: String?
    var appRunning = false
    var isPasswordManager = false
    /// The field still answers. One in a window that has closed does not.
    var elementAlive = false
    /// It is still the field that app would type into.
    var stillFocused = false
    var isSecure = false
    var isWritable = false
}

enum MediaInsertionVerdict: Equatable {
    case insert(appName: String)
    case copy

    /// The only place that says whether words may be inserted. Anything unknown means Copy, so the
    /// button is never one that does nothing.
    static func evaluate(_ signals: MediaInsertionSignals) -> MediaInsertionVerdict {
        guard signals.accessibilityTrusted, signals.appRunning, !signals.isPasswordManager,
              signals.elementAlive, signals.stillFocused, !signals.isSecure, signals.isWritable,
              let name = signals.appName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty
        else { return .copy }
        return .insert(appName: name)
    }

    /// The button's words for `selection`. With nothing selected there is nothing to insert.
    func title(selection: String) -> String {
        guard case .insert(let name) = self, !selection.isEmpty else { return "Copy" }
        return "Insert in \(name)"
    }

    func inserts(_ selection: String) -> Bool {
        if case .insert = self { return !selection.isEmpty }
        return false
    }
}

/// The text field that had the caret when the viewer opened, kept by its accessibility element.
/// Holds where the caret was, and nothing of what is written there. Main thread only.
@MainActor
final class MediaInsertionTarget {
    let pid: pid_t
    private let element: AXUIElement
    private var range: CFRange?
    private static let timeout: Float = 0.2

    private init(pid: pid_t, element: AXUIElement, range: CFRange?) {
        self.pid = pid
        self.element = element
        self.range = range
    }

    /// The field `pid` would type into, or nil when it has none or will not say.
    static func capture(pid: pid_t) -> MediaInsertionTarget? {
        guard pid != getpid(), let element = Inserter.captureFocusedElement(for: pid, timeout: timeout) else { return nil }
        AXUIElementSetMessagingTimeout(element, timeout)
        let target = MediaInsertionTarget(pid: pid, element: element, range: selectedRange(of: element))
        guard case .insert = target.verdict() else { return nil }
        return target
    }

    func signals() -> MediaInsertionSignals {
        var signals = MediaInsertionSignals()
        signals.accessibilityTrusted = AXIsProcessTrusted()
        guard signals.accessibilityTrusted, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
            return signals
        }
        signals.appRunning = true
        signals.appName = app.localizedName
        signals.isPasswordManager = LylaControlPrivacy.isPasswordManager(bundleID: app.bundleIdentifier)

        // One round trip, so the role and the subrole that marks a password field come together.
        let values = ScreenContext.attributes(element, [
            kAXRoleAttribute, kAXSubroleAttribute, kAXEnabledAttribute, "AXEditable", kAXNumberOfCharactersAttribute,
        ])
        var described = PhoneSyncPasteElement()
        described.role = values[0] as? String
        described.subrole = values[1] as? String
        described.enabled = (values[2] as? Bool) ?? true
        described.editable = (values[3] as? Bool) == true
        described.hasCharacterCount = values[4] is NSNumber
        signals.elementAlive = described.role?.isEmpty == false
        // One that does not answer is not asked six more times.
        guard signals.elementAlive else { return signals }
        described.selectedTextSettable = Self.isSettable(element, kAXSelectedTextAttribute)
        described.selectedTextRangeSettable = Self.isSettable(element, kAXSelectedTextRangeAttribute)
        described.inWebEngine = ScreenContext.isElectronOrChromium(app)
        signals.isSecure = PhoneSyncPasteTarget.isSecure(described)
        signals.isWritable = PhoneSyncPasteTarget.isEditableInput(described)
        if let focused = Inserter.captureFocusedElement(for: pid, timeout: Self.timeout) {
            signals.stillFocused = CFEqual(focused, element)
        }
        return signals
    }

    func verdict() -> MediaInsertionVerdict { MediaInsertionVerdict.evaluate(signals()) }

    /// Types `text` at the caret that was there when the viewer opened. Checked again first.
    ///
    /// A native field takes it through accessibility, and the app it is in stays where it is.
    /// Chromium and Electron fields say they took text they did not, so for those the app comes
    /// to the front and Yap's own paste is used. False when nothing was typed.
    func insert(_ text: String, config: Config) async -> Bool {
        guard !text.isEmpty, case .insert = verdict() else { return false }
        let app = NSRunningApplication(processIdentifier: pid)
        let web = app.map(ScreenContext.isElectronOrChromium) ?? false
        if !web, Self.isSettable(element, kAXSelectedTextAttribute) {
            restoreCaret()
            let before = Self.selectedRange(of: element)
            guard AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) == .success
            else { return false }
            // The caret now stands behind what was typed. A field that took nothing has not moved.
            let after = Self.selectedRange(of: element)
            range = after
            guard let before, let after else { return true }
            return after.location != before.location || after.length != before.length
        }
        guard let app else { return false }
        app.activate()
        for _ in 0..<20 where NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        // Whatever has the caret now gets the keystroke, so it has to be the same field still.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, case .insert = verdict() else { return false }
        restoreCaret()
        return PhoneSyncPasteTarget.insert(text, config: config)
    }

    private func restoreCaret() {
        guard var range, Self.isSettable(element, kAXSelectedTextRangeAttribute),
              let value = AXValueCreate(.cfRange, &range)
        else { return }
        AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value)
    }

    private static func isSettable(_ element: AXUIElement, _ name: String) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success && settable.boolValue
    }

    private static func selectedRange(of element: AXUIElement) -> CFRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID()
        else { return nil }
        var range = CFRange()
        return AXValueGetValue(value as! AXValue, .cfRange, &range) ? range : nil
    }
}

/// Remembers which app the user came to Yap from: the one that had the caret, once Yap's own
/// window is in front. Keeps its process identifier and nothing else.
@MainActor
final class MediaPreviousApp {
    private var last: pid_t?
    private var observer: NSObjectProtocol?

    func start() {
        guard observer == nil else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard let pid = app?.processIdentifier, pid != getpid(), app?.activationPolicy == .regular else { return }
            MainActor.assumeIsolated { self?.last = pid }
        }
    }

    /// The app in front, or the last one that was when that is Yap.
    var pid: pid_t? {
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() {
            return front.processIdentifier
        }
        // Yap never owns the menu bar, so whose it is says who was in front before it.
        return last ?? NSWorkspace.shared.menuBarOwningApplication
            .map(\.processIdentifier).flatMap { $0 == getpid() ? nil : $0 }
    }
}
