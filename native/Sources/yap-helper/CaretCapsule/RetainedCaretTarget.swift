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
    case selectionUnknown
    case selectionTooLong
    case notEditable
    /// Something was copied while the text was on its way. The text is dropped, as copying it would
    /// overwrite what the user has just copied.
    case clipboardChanged

    /// Whether the text may go on the clipboard, since it did not go into the field.
    var allowsCopy: Bool { self != .clipboardChanged }

    /// Said to the user, before what happened to the text instead.
    var reason: String {
        switch self {
        case .unavailable: return "Yap can’t type right now"
        case .secure: return "Yap never types into password fields"
        case .appChanged: return "Another app is in front"
        case .fieldChanged: return "The text field changed"
        case .selectionChanged: return "The selection changed"
        case .selectionUnknown: return "Yap can’t read that selection"
        case .selectionTooLong: return "That’s too much text"
        case .notEditable: return "No text field is focused"
        case .clipboardChanged: return "Clipboard changed — insertion cancelled"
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

    /// Whether typing now would replace nothing but what was remembered. `exact` wants that very
    /// selection. Otherwise a caret that merely moved in the same field is fine, but selected text is
    /// overwritten only if it is the same words in the same place, and a field that does not say what
    /// is selected is never trusted. `text` is what is selected now, asked for only when it matters.
    static func refusal(
        remembered: NSRange, rememberedText: String?, now: NSRange?, exact: Bool, text: () -> String?
    ) -> CaretTargetRefusal? {
        guard let now else { return .selectionChanged }
        guard now.length > 0 else { return exact ? .selectionChanged : nil }
        guard now == remembered, let rememberedText, text() == rememberedText else { return .selectionChanged }
        return nil
    }
}

// MARK: - Asking other apps

/// Asks other apps about their fields away from the main thread, which also runs the event tap that
/// every key passes through: an app that hangs must not hold up the keyboard.
enum CaretTargetQueue {
    /// The longest anyone waits for an answer.
    static let limit: TimeInterval = 0.6
    private static let queue = DispatchQueue(label: "yap.caret-target", qos: .userInitiated)

    /// Whether an answer is still wanted. Safe from any thread.
    final class Ticket: @unchecked Sendable {
        private enum State { case open, claimed, done }
        private let lock = NSLock()
        private var state = State.open

        /// True when the answer is still wanted, which from then on is waited for however long it
        /// takes. False when it was given up on: whatever was about to be done must not be.
        func claim() -> Bool { move(from: [.open], to: .claimed) }
        fileprivate var isOpen: Bool { lock.withLock { state == .open } }
        fileprivate func giveUp() -> Bool { move(from: [.open], to: .done) }
        fileprivate func finish() -> Bool { move(from: [.open, .claimed], to: .done) }

        private func move(from: Set<State>, to next: State) -> Bool {
            lock.withLock {
                guard from.contains(state) else { return false }
                state = next
                return true
            }
        }
    }

    /// Runs `work` on the queue and hands its answer to `done` on the main thread, once. After
    /// `limit` seconds `done` hears `late` instead.
    static func ask<Answer>(
        within limit: TimeInterval = limit, late: Answer, _ work: @escaping (Ticket) -> Answer,
        done: @escaping (Answer) -> Void
    ) {
        let ticket = Ticket()
        queue.async {
            guard ticket.isOpen else { return }
            let answer = work(ticket)
            DispatchQueue.main.async { if ticket.finish() { done(answer) } }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + limit) { if ticket.giveUp() { done(late) } }
    }
}

// MARK: - Target

/// What a remembered field is checked against, so a test can stand in for the Mac. The questions
/// go to other apps: ask them on `CaretTargetQueue`.
struct CaretTargetEnvironment {
    var sessionUnlocked: () -> Bool
    var accessibilityTrusted: () -> Bool
    var secureInput: () -> Bool
    var frontmostApp: () -> PhoneSyncPasteApp?
    /// The element that has the keyboard anywhere on this Mac, given the app in front. `behindYap`
    /// looks past a panel of Yap's own, at the field the app in front goes back to.
    var focusedElement: (_ front: PhoneSyncPasteApp, _ behindYap: Bool) -> AXUIElement?
    var describe: (PhoneSyncPasteApp, AXUIElement) -> PhoneSyncPasteElement?
    var selection: (AXUIElement) -> NSRange?
    /// The whole selection, or nil when there is none or it is longer than `longestSelection`.
    var selectedText: (AXUIElement) -> String?

    static let longestSelection = 6_000
    private static let timeout: Float = 0.15

    static func live() -> CaretTargetEnvironment {
        let probe = PhoneSyncPasteProbe()
        return CaretTargetEnvironment(
            sessionUnlocked: { PhoneSyncPasteTarget.sessionUnlocked(CGSessionCopyCurrentDictionary() as? [String: Any]) },
            accessibilityTrusted: { AXIsProcessTrusted() },
            secureInput: { SecureInput.isOn },
            frontmostApp: {
                NSWorkspace.shared.frontmostApplication.map {
                    PhoneSyncPasteApp(name: $0.localizedName, bundleID: $0.bundleIdentifier, pid: $0.processIdentifier)
                }
            },
            focusedElement: { front, behindYap in
                let system = AXUIElementCreateSystemWide()
                if let element = element(system, kAXFocusedUIElementAttribute) {
                    guard behindYap, pid(of: element) == getpid() else { return element }
                    return fieldFocused(inApp: front.pid)
                }
                // Some apps answer only when asked themselves. That says nothing about a panel
                // floating over them, so it counts only if the keyboard is theirs.
                guard let holder = element(system, kAXFocusedApplicationAttribute).flatMap(pid(of:)),
                      holder == front.pid || (behindYap && holder == getpid())
                else { return nil }
                return fieldFocused(inApp: front.pid)
            },
            describe: { app, element in probe.focus(front: app, element: element)?.description },
            selection: { element in
                let answer = ScreenContext.SelectionReader.live(element, timeout: timeout)
                    .attribute(kAXSelectedTextRangeAttribute)
                guard let value = answer.value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
                var range = CFRange()
                guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0
                else { return nil }
                return NSRange(location: range.location, length: range.length)
            },
            selectedText: { element in
                let found = try? ScreenContext.selectedPrefix(
                    .live(element, timeout: timeout, budget: 0.3), maxLength: longestSelection)
                return found.flatMap { $0.clipped ? nil : $0.text }
            })
    }

    private static func fieldFocused(inApp pid: pid_t) -> AXUIElement? {
        element(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute)
    }

    private static func element(_ parent: AXUIElement, _ name: String) -> AXUIElement? {
        AXUIElementSetMessagingTimeout(parent, timeout)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(parent, name as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return (value as! AXUIElement)
    }

    private static func pid(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }
}

/// The field, and the place in it, that had the keyboard when the user asked for something. It is
/// looked at again before any text goes in, and refused unless it is still that field.
struct RetainedCaretTarget {
    /// The app the keyboard belongs to. A floating panel can make that another than the one in front.
    let app: PhoneSyncPasteApp
    let element: AXUIElement
    let selection: NSRange
    /// The words selected, when any are.
    let selectedText: String?

    /// Fails for a field that does not say where its caret is, or what is selected: it could not be
    /// checked again later.
    static func capture(_ environment: CaretTargetEnvironment) -> Result<RetainedCaretTarget, CaretTargetRefusal> {
        focused(environment).flatMap { app, element in
            guard let selection = environment.selection(element) else { return .failure(.selectionUnknown) }
            guard selection.length > 0 else {
                return .success(RetainedCaretTarget(app: app, element: element, selection: selection, selectedText: nil))
            }
            guard selection.length <= CaretTargetEnvironment.longestSelection else { return .failure(.selectionTooLong) }
            guard let text = environment.selectedText(element) else { return .failure(.selectionUnknown) }
            return .success(RetainedCaretTarget(app: app, element: element, selection: selection, selectedText: text))
        }
    }

    /// Nil when text may go in now.
    func refusal(_ environment: CaretTargetEnvironment, exactSelection: Bool = false) -> CaretTargetRefusal? {
        let before = environment.frontmostApp()?.pid
        switch Self.focused(environment, expecting: app.pid) {
        case .failure(let refusal): return refusal
        case .success(let (_, current)):
            guard CFEqual(current, element) else { return .fieldChanged }
            if let refusal = CaretTargetRules.refusal(
                remembered: selection, rememberedText: selectedText, now: environment.selection(current),
                exact: exactSelection, text: { environment.selectedText(current) })
            {
                return refusal
            }
        }
        // Reading all that took a moment, in which the keyboard may have gone elsewhere.
        guard let front = environment.frontmostApp(), front.pid == before else { return .appChanged }
        let last = environment.focusedElement(front, false)
        guard !environment.secureInput() else { return .secure }
        return last.map { CFEqual($0, element) } == true ? nil : .fieldChanged
    }

    /// `Notes · at cursor`.
    var label: String {
        let name = app.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return "\(name.isEmpty ? "Text field" : name) · \(selection.length > 0 ? "replaces selection" : "at cursor")"
    }

    /// The editable field that has the keyboard, and the app it belongs to. The first check to fail
    /// answers.
    private static func focused(
        _ environment: CaretTargetEnvironment, expecting pid: pid_t? = nil
    ) -> Result<(PhoneSyncPasteApp, AXUIElement), CaretTargetRefusal> {
        guard environment.sessionUnlocked(), environment.accessibilityTrusted() else { return .failure(.unavailable) }
        guard !environment.secureInput() else { return .failure(.secure) }
        guard let front = environment.frontmostApp() else { return .failure(.notEditable) }
        // Yap's own window: there is no other app's cursor to go back to.
        guard front.pid != getpid() else { return .failure(pid == nil ? .notEditable : .appChanged) }
        guard !MakimaControlPrivacy.isPasswordManager(bundleID: front.bundleID) else { return .failure(.secure) }
        guard let element = environment.focusedElement(front, pid == nil),
              let description = environment.describe(front, element)
        else { return .failure(pid == nil ? .notEditable : .fieldChanged) }
        if let owner = description.owner, MakimaControlPrivacy.isPasswordManager(bundleID: owner.bundleID) {
            return .failure(.secure)
        }
        // A helper process of the app in front has no name, and the keys go to the app.
        let app = description.owner.flatMap { $0.name == nil ? nil : $0 } ?? front
        guard app.pid != getpid() else { return .failure(pid == nil ? .notEditable : .appChanged) }
        if let pid, app.pid != pid { return .failure(.appChanged) }
        if let refusal = CaretTargetRules.refusal(for: description) { return .failure(refusal) }
        return .success((app, element))
    }
}

// MARK: - Typing into it

/// Remembers the field that has the keyboard, and later pastes into that field or not at all.
struct CaretPaster {
    var environment = CaretTargetEnvironment.live()
    /// Puts text on the clipboard. Nil when it could not. Main thread.
    var load: (String) -> Inserter.LoadedClipboard? = { text in
        MainActor.assumeIsolated { Inserter.loadClipboard(text) }
    }
    /// Presses ⌘ and a key in one app, whatever has the keyboard. Any thread.
    var press: (CGKeyCode, pid_t) -> Void = Inserter.pressCommand

    /// Main thread. `done` hears the answer there, within `CaretTargetQueue.limit`.
    func capture(done: @escaping (Result<RetainedCaretTarget, CaretTargetRefusal>) -> Void) {
        let environment = environment
        CaretTargetQueue.ask(late: .failure(.unavailable), { _ in RetainedCaretTarget.capture(environment) }, done: done)
    }

    /// Main thread. The clipboard is made ready first, as that can take a while. Then the field is
    /// looked at on `CaretTargetQueue`, and the paste is sent from there the moment it passes, to the
    /// field's app alone. `done` hears nil once it was sent, or why nothing was: a check that takes
    /// too long sends nothing either.
    func paste(
        _ text: String, into target: RetainedCaretTarget, exactSelection: Bool,
        done: @escaping (CaretTargetRefusal?) -> Void
    ) {
        let key = Inserter.keyCodeForV()
        guard let clipboard = load(text) else {
            done(.unavailable)
            return
        }
        CaretTargetQueue.ask(late: CaretTargetRefusal?.some(.unavailable), { [environment, press] ticket in
            if let refusal = target.refusal(environment, exactSelection: exactSelection) { return refusal }
            guard clipboard.isCurrent() else { return .clipboardChanged }
            // The user was already told it did not work.
            guard ticket.claim() else { return .unavailable }
            press(key, target.app.pid)
            return nil
        }, done: { refusal in
            guard let refusal else {
                clipboard.finish()
                done(nil)
                return
            }
            // Whatever else went wrong, a newer clipboard is the user's and stays.
            let isOurs = clipboard.isCurrent()
            clipboard.putBack()
            done(isOurs ? refusal : .clipboardChanged)
        })
    }
}
