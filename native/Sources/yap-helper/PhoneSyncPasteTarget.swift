import AppKit
import ApplicationServices
import Carbon.HIToolbox

// MARK: - What has keyboard focus

/// An app a paste may land in.
struct PhoneSyncPasteApp: Equatable, Sendable {
    var name: String?
    var bundleID: String?
    var pid: pid_t = 0
}

/// What accessibility says about the element that has keyboard focus. A role of nil means the
/// element could not be read.
struct PhoneSyncPasteElement: Equatable, Sendable {
    /// The app the element belongs to, when that is not the frontmost one: Spotlight, or a
    /// password manager's quick-access panel floating over another app. Its `name` is nil for a
    /// helper process of the frontmost app (a browser's renderer), which is not worth naming.
    var owner: PhoneSyncPasteApp?
    var role: String?
    var subrole: String?
    var enabled = true
    /// `AXSelectedText` can be set: the element takes typed text.
    var selectedTextSettable = false
    var selectedTextRangeSettable = false
    /// `AXEditable`, which Chromium sets on editable web content.
    var editable = false
    /// `AXNumberOfCharacters` exists: the element holds text.
    var hasCharacterCount = false
    /// The app draws its interface with Chromium or Electron.
    var inWebEngine = false
    /// The app holds secure keyboard entry, as it does while a password is being typed.
    var secureInput = false
    /// The app was only just asked to describe itself, so what it reports may not be complete.
    var settling = false
}

/// Everything a paste asks this Mac, each question put only once the one before it passed.
struct PhoneSyncPasteEnvironment {
    var sessionUnlocked: @MainActor () -> Bool
    var accessibilityTrusted: @MainActor () -> Bool
    var frontmostApp: @MainActor () -> PhoneSyncPasteApp?
    var focusedElement: @MainActor (PhoneSyncPasteApp) -> PhoneSyncPasteElement?

    /// A Mac with nowhere to paste: every request is declined.
    static var nowhere: PhoneSyncPasteEnvironment {
        PhoneSyncPasteEnvironment(
            sessionUnlocked: { false }, accessibilityTrusted: { false }, frontmostApp: { nil },
            focusedElement: { _ in nil })
    }
}

// MARK: - Decision

enum PhoneSyncPasteTarget {
    enum Verdict: Equatable {
        case paste(PhoneSyncPasteApp)
        case decline(PhoneSyncPasteDecline)
        /// No input found, but the app is still describing itself: worth another look shortly.
        case settling
    }

    /// Roles that are never a text input, whatever else they claim about themselves.
    static let neverInputRoles: Set<String> = [
        kAXButtonRole, kAXMenuButtonRole, kAXPopUpButtonRole, kAXCheckBoxRole, kAXRadioButtonRole,
        kAXDisclosureTriangleRole, kAXMenuRole, kAXMenuItemRole, kAXMenuBarRole, kAXMenuBarItemRole,
        kAXScrollBarRole, kAXSliderRole, kAXIncrementorRole, kAXValueIndicatorRole, kAXImageRole,
        kAXStaticTextRole, "AXLink", kAXTabGroupRole, kAXToolbarRole, kAXListRole, kAXOutlineRole,
        kAXTableRole, kAXRowRole, kAXColumnRole, kAXBrowserRole, kAXDockItemRole,
    ]

    /// Containers a Chromium or Electron app may report in place of the editable region inside.
    static let webContainerRoles: Set<String> = [kAXGroupRole, kAXUnknownRole]

    /// Whether to paste, asked in a fixed order. The first check to fail answers, and the
    /// checks after it are never made.
    @MainActor
    static func verdict(enabled: Bool, environment: PhoneSyncPasteEnvironment) -> Verdict {
        guard enabled else { return .decline(.disabled) }
        guard environment.sessionUnlocked() else { return .decline(.screenLocked) }
        guard environment.accessibilityTrusted() else { return .decline(.noAccessibility) }
        guard let front = environment.frontmostApp() else { return .decline(.noFocusedInput) }
        guard !MakimaControlPrivacy.isPasswordManager(bundleID: front.bundleID) else {
            return .decline(.passwordManager)
        }
        guard let element = environment.focusedElement(front) else { return .decline(.noFocusedInput) }
        // The keystroke goes to whoever owns the focused element, which a floating panel can
        // make a different app from the frontmost one.
        if let owner = element.owner, MakimaControlPrivacy.isPasswordManager(bundleID: owner.bundleID) {
            return .decline(.passwordManager)
        }
        guard !isSecure(element) else { return .decline(.secureField) }
        guard isEditableInput(element) else { return element.settling ? .settling : .decline(.noFocusedInput) }
        if let owner = element.owner, owner.name != nil { return .paste(owner) }
        return .paste(front)
    }

    static func isSecure(_ element: PhoneSyncPasteElement) -> Bool {
        element.role == "AXSecureTextField" || element.subrole == "AXSecureTextField" || element.secureInput
    }

    /// An enabled text field, anything that takes typed text, or editable web content. An
    /// element that will not say what it is never counts: it could be a password field.
    static func isEditableInput(_ element: PhoneSyncPasteElement) -> Bool {
        guard let role = element.role, !role.isEmpty, element.enabled, !neverInputRoles.contains(role) else {
            return false
        }
        if Inserter.textRoles.contains(role) || element.selectedTextSettable { return true }
        let container = role == "AXWebArea" || (element.inWebEngine && webContainerRoles.contains(role))
        return container && element.selectedTextRangeSettable && (element.editable || element.hasCharacterCount)
    }

    /// Someone is logged in at this Mac's own screen and it is not locked.
    static func sessionUnlocked(_ session: [String: Any]?) -> Bool {
        guard let session else { return false }
        return session["kCGSSessionOnConsoleKey"] as? Bool == true
            && session["CGSSessionScreenIsLocked"] as? Bool != true
    }

    /// Whether `pid` is the process holding secure keyboard entry. A process in the background
    /// that left it switched on says nothing about the field in front.
    static func holdsSecureInput(_ pids: [pid_t], session: [String: Any]?, secureInputEnabled: Bool) -> Bool {
        guard secureInputEnabled, let holder = (session?["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value
        else { return false }
        return pids.contains(holder)
    }

    /// Pastes with Yap's own inserter, which puts the previous clipboard back as dictation does.
    /// The focus was just checked more strictly than the inserter's Auto mode would, so that
    /// mode is skipped, and nothing is left on the clipboard if the paste cannot be made.
    @MainActor
    static func insert(_ text: String, config: Config) -> Bool {
        var delivery = config
        delivery.paste = .always
        delivery.autoCopyWhenNoField = false
        let result = Inserter.deliver(text, config: delivery)
        return result.delivery == .pasted || result.delivery == .pastedAndCopied
    }
}

// MARK: - This Mac

extension PhoneSyncPasteEnvironment {
    /// This Mac as it is right now.
    static func live() -> PhoneSyncPasteEnvironment {
        let probe = PhoneSyncPasteProbe()
        return PhoneSyncPasteEnvironment(
            sessionUnlocked: {
                PhoneSyncPasteTarget.sessionUnlocked(CGSessionCopyCurrentDictionary() as? [String: Any])
            },
            accessibilityTrusted: { AXIsProcessTrusted() },
            frontmostApp: {
                NSWorkspace.shared.frontmostApplication.map {
                    PhoneSyncPasteApp(name: $0.localizedName, bundleID: $0.bundleIdentifier, pid: $0.processIdentifier)
                }
            },
            focusedElement: { probe.focusedElement(front: $0) })
    }
}

/// Reads the focused element through the accessibility API. Each one is used from one thread only.
final class PhoneSyncPasteProbe: @unchecked Sendable {
    /// How long a Chromium or Electron app gets to build its accessibility tree after first
    /// being asked for it.
    private static let settleWindow: CFTimeInterval = 0.6
    /// A hung app must not hold up the answer to the iPhone.
    private static let messagingTimeout: Float = 0.3
    private var firstAsked: [pid_t: CFAbsoluteTime] = [:]

    func focusedElement(front: PhoneSyncPasteApp) -> PhoneSyncPasteElement? {
        focus(front: front)?.description
    }

    /// The focused element and what it says about itself. `element` is nil while an app that was
    /// only just asked to describe itself has not said what is focused.
    /// `known` is described instead of asking the system what is focused.
    func focus(
        front: PhoneSyncPasteApp, element known: AXUIElement? = nil
    ) -> (element: AXUIElement?, description: PhoneSyncPasteElement)? {
        var result = PhoneSyncPasteElement()
        let frontApp = NSRunningApplication(processIdentifier: front.pid)
        result.inWebEngine = frontApp.map(ScreenContext.isElectronOrChromium) ?? false
        if result.inWebEngine {
            // These apps describe their text fields only once asked to.
            ScreenContext.enableElectronAccessibility(pid: front.pid)
            result.settling = isSettling(front.pid)
        }
        guard let element = known ?? Self.focused(front) else { return result.settling ? (nil, result) : nil }
        AXUIElementSetMessagingTimeout(element, Self.messagingTimeout)

        var pids = [front.pid]
        var ownerPID: pid_t = 0
        if AXUIElementGetPid(element, &ownerPID) == .success, ownerPID != front.pid {
            pids.append(ownerPID)
            let owner = NSRunningApplication(processIdentifier: ownerPID)
            // A process that can never come to the front is a helper of the app that is.
            let standsAlone = owner.map { $0.activationPolicy != .prohibited } ?? false
            result.owner = PhoneSyncPasteApp(
                name: standsAlone ? owner?.localizedName : nil, bundleID: owner?.bundleIdentifier, pid: ownerPID)
            if standsAlone { result.inWebEngine = owner.map(ScreenContext.isElectronOrChromium) ?? false }
        }

        // One round trip, so the role and the subrole that marks a password field are read
        // together or not at all.
        let values = ScreenContext.attributes(element, [
            kAXRoleAttribute, kAXSubroleAttribute, kAXEnabledAttribute, "AXEditable", kAXNumberOfCharactersAttribute,
        ])
        result.role = values[0] as? String
        result.subrole = values[1] as? String
        result.enabled = (values[2] as? Bool) ?? true
        result.editable = (values[3] as? Bool) == true
        result.hasCharacterCount = values[4] is NSNumber
        result.selectedTextSettable = Self.isSettable(element, kAXSelectedTextAttribute)
        result.selectedTextRangeSettable = Self.isSettable(element, kAXSelectedTextRangeAttribute)
        result.secureInput = PhoneSyncPasteTarget.holdsSecureInput(
            pids, session: CGSessionCopyCurrentDictionary() as? [String: Any],
            secureInputEnabled: IsSecureEventInputEnabled())
        return (element, result)
    }

    /// True for a short while after the first time an app is looked at.
    private func isSettling(_ pid: pid_t) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        if let asked = firstAsked[pid] { return now - asked < Self.settleWindow }
        if firstAsked.count >= 64 { firstAsked.removeAll() }
        firstAsked[pid] = now
        return true
    }

    private static func focused(_ front: PhoneSyncPasteApp) -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, messagingTimeout)
        if let element = element(systemWide, kAXFocusedUIElementAttribute) { return element }
        let app = AXUIElementCreateApplication(front.pid)
        AXUIElementSetMessagingTimeout(app, messagingTimeout)
        return element(app, kAXFocusedUIElementAttribute)
    }

    private static func element(_ parent: AXUIElement, _ name: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(parent, name as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return (value as! AXUIElement)
    }

    private static func isSettable(_ element: AXUIElement, _ name: String) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success && settable.boolValue
    }
}
