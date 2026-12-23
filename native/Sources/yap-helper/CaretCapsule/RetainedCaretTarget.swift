import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Whether some app has secure keyboard entry on, as while a password is typed.
enum SecureInput {
    static var isOn: Bool { IsSecureEventInputEnabled() }
}

// MARK: - Rules

/// Why text is not put into a field that was remembered earlier.
enum CaretTargetRefusal: Error, Equatable {
    /// The Mac is locked, or Yap has no Accessibility access.
    case unavailable
    case secure
    case appChanged
    case fieldChanged
    case selectionChanged
    case notEditable

    /// Said to the user, before what happened to the text instead.
    var reason: String {
        switch self {
        case .unavailable: return "Yap can’t type right now"
        case .secure: return "Yap never types into password fields"
        case .appChanged: return "Another app is in front"
        case .fieldChanged: return "The text field changed"
        case .selectionChanged: return "The selection changed"
        case .notEditable: return "No text field is focused"
        }
    }
}

enum CaretTargetRules {
    static func isSecure(role: String?, subrole: String?) -> Bool {
        role == "AXSecureTextField" || subrole == "AXSecureTextField"
    }

    /// Whether a field may be typed into at all. The password check comes first.
    static func refusal(for element: PhoneSyncPasteElement) -> CaretTargetRefusal? {
        if PhoneSyncPasteTarget.isSecure(element) { return .secure }
        return PhoneSyncPasteTarget.isEditableInput(element) ? nil : .notEditable
    }

    /// Whether what is selected now may be replaced. `exact` wants the selection that was
    /// remembered. Otherwise a caret that merely moved in the same field is fine, but text selected
    /// since is not overwritten, and a field that stopped saying what is selected is not trusted.
    static func refusal(remembered: NSRange?, now: NSRange?, exact: Bool) -> CaretTargetRefusal? {
        if exact { return remembered != nil && now == remembered ? nil : .selectionChanged }
        guard let now else { return remembered == nil ? nil : .selectionChanged }
        guard now.length > 0 else { return nil }
        return now == remembered ? nil : .selectionChanged
    }
}

// MARK: - Target

/// What a remembered field is checked against, so a test can stand in for the Mac.
struct CaretTargetEnvironment {
    var sessionUnlocked: () -> Bool
    var accessibilityTrusted: () -> Bool
    var secureInput: () -> Bool
    var frontmostApp: () -> PhoneSyncPasteApp?
    var focus: (PhoneSyncPasteApp) -> (element: AXUIElement, description: PhoneSyncPasteElement)?
    var selection: (AXUIElement) -> NSRange?
    /// The whole selection, or nil when there is none or it is longer than a rewrite takes.
    var selectedText: (AXUIElement) -> String?

    static let longestSelection = 6_000

    static func live(probe: PhoneSyncPasteProbe = PhoneSyncPasteProbe()) -> CaretTargetEnvironment {
        CaretTargetEnvironment(
            sessionUnlocked: { PhoneSyncPasteTarget.sessionUnlocked(CGSessionCopyCurrentDictionary() as? [String: Any]) },
            accessibilityTrusted: { AXIsProcessTrusted() },
            secureInput: { SecureInput.isOn },
            frontmostApp: {
                NSWorkspace.shared.frontmostApplication.map {
                    PhoneSyncPasteApp(name: $0.localizedName, bundleID: $0.bundleIdentifier, pid: $0.processIdentifier)
                }
            },
            focus: { app in
                // Asked of the app rather than of the system: Yap's own menu or panel may be open.
                guard let focused = Inserter.captureFocusedElement(for: app.pid),
                      let found = probe.focus(front: app, element: focused), let element = found.element
                else { return nil }
                return (element, found.description)
            },
            selection: { element in
                let answer = ScreenContext.SelectionReader.live(element).attribute(kAXSelectedTextRangeAttribute)
                guard let value = answer.value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
                var range = CFRange()
                guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0
                else { return nil }
                return NSRange(location: range.location, length: range.length)
            },
            selectedText: { element in
                let found = try? ScreenContext.selectedPrefix(.live(element), maxLength: longestSelection)
                return found.flatMap { $0.clipped ? nil : $0.text }
            })
    }
}

/// The field, and the place in it, that had the keyboard when the user asked for something. It is
/// looked at again before any text goes in, and refused unless it is still that field.
struct RetainedCaretTarget {
    let app: PhoneSyncPasteApp
    let element: AXUIElement
    let selection: NSRange?

    static func capture(_ environment: CaretTargetEnvironment) -> Result<RetainedCaretTarget, CaretTargetRefusal> {
        focused(environment).map { app, element in
            RetainedCaretTarget(app: app, element: element, selection: environment.selection(element))
        }
    }

    /// Nil when text may go in now.
    func refusal(_ environment: CaretTargetEnvironment, exactSelection: Bool = false) -> CaretTargetRefusal? {
        switch Self.focused(environment, expecting: app.pid) {
        case .failure(let refusal): return refusal
        case .success(let (_, current)):
            guard CFEqual(current, element) else { return .fieldChanged }
            return CaretTargetRules.refusal(
                remembered: selection, now: environment.selection(current), exact: exactSelection)
        }
    }

    /// `Notes · at cursor`.
    var label: String {
        let name = app.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let place = (selection?.length ?? 0) > 0 ? "replaces selection" : "at cursor"
        return "\(name.isEmpty ? "Text field" : name) · \(place)"
    }

    /// The editable field that has the keyboard. The first check to fail answers.
    private static func focused(
        _ environment: CaretTargetEnvironment, expecting pid: pid_t? = nil
    ) -> Result<(PhoneSyncPasteApp, AXUIElement), CaretTargetRefusal> {
        guard environment.sessionUnlocked(), environment.accessibilityTrusted() else { return .failure(.unavailable) }
        guard !environment.secureInput() else { return .failure(.secure) }
        guard let front = environment.frontmostApp() else { return .failure(.notEditable) }
        if let pid, front.pid != pid { return .failure(.appChanged) }
        // Yap's own window: there is no other app's cursor to go back to.
        guard front.pid != getpid() else { return .failure(.notEditable) }
        guard !LylaControlPrivacy.isPasswordManager(bundleID: front.bundleID) else { return .failure(.secure) }
        guard let (element, description) = environment.focus(front) else {
            return .failure(pid == nil ? .notEditable : .fieldChanged)
        }
        if let refusal = CaretTargetRules.refusal(for: description) { return .failure(refusal) }
        return .success((front, element))
    }
}
