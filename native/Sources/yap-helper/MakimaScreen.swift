import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Accessible structure only. Do not feed aggregated web-area values, drafts or window titles to speech.
struct MakimaNode {
    enum Kind { case container, main, conversation, answer, message, content, excluded }
    let kind: Kind
    let text: String
    let children: [MakimaNode]
    let containsFocus: Bool

    init(_ kind: Kind, _ text: String = "", _ children: [MakimaNode] = [], focused: Bool = false) {
        self.kind = kind
        self.text = text
        self.children = children
        containsFocus = focused || children.contains(where: \.containsFocus)
    }

    static func classify(role: String, semantics: String, protected: Bool) -> Kind {
        let terms = Set(semantics.lowercased().split { !$0.isLetter }.map(String.init))
        if protected || ["AXTextField", "AXTextArea", "AXSecureTextField", "AXComboBox",
                         "AXMenuBar", "AXToolbar", "AXButton", "AXMenu", "AXCheckBox",
                         "AXPopUpButton", "AXSearchField", "AXSlider", "AXProgressIndicator",
                         "AXBusyIndicator", "AXScrollBar", "AXMenuItem"].contains(role)
            || !terms.isDisjoint(with: ["secure", "password", "navigation", "axlandmarknavigation",
                                        "sidebar", "toolbar", "banner", "axlandmarkbanner", "textbox",
                                        "axsecuretextfield", "status", "axapplicationstatus",
                                        "progressbar", "progress", "timer", "axapplicationtimer",
                                        "axlandmarkcontentinfo", "contentinfo", "footer", "editable",
                                        "user", "outgoing", "prompt"]) {
            return .excluded
        }
        if ["AXStaticText", "AXHeading", "AXCell"].contains(role) { return .content }
        if !terms.isDisjoint(with: ["assistant", "response", "answer"]) { return .answer }
        if !terms.isDisjoint(with: ["log", "axapplicationlog", "conversation", "chat", "transcript"]) {
            return .conversation
        }
        if ["AXRow", "AXListItem", "AXArticle"].contains(role)
            || !terms.isDisjoint(with: ["message", "article", "axdocumentarticle"]) { return .message }
        if !terms.isDisjoint(with: ["main", "axlandmarkmain"]) { return .main }
        return .container
    }

    /// Find a pane containing the focused element, even if the element itself is an excluded editor.
    private var focusedScope: Self? {
        guard containsFocus else { return nil }
        if let scope = children.first(where: \.containsFocus)?.focusedScope { return scope }
        if kind == .conversation || kind == .main ||
            children.contains(where: { $0.kind == .conversation || $0.kind == .main }) { return self }
        return nil
    }

    private var body: String? {
        guard kind != .excluded else { return nil }
        var lines = children.compactMap(\.body)
        if kind == .content {
            let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty { lines.insert(line, at: 0) }
        }
        let passage = lines.joined(separator: "\n")
        return passage.contains(where: { $0.isLetter || $0.isNumber }) ? passage : nil
    }

    private func latest(_ kinds: Set<Kind>) -> Self? {
        guard kind != .excluded else { return nil }
        if kinds.contains(kind), body != nil { return self }
        for child in children.reversed() {
            if let match = child.latest(kinds) { return match }
        }
        return nil
    }

    /// Walk through a log's redundant wrappers until there are sibling groups.
    /// Keep a mixed text-and-group passage together so its first line survives.
    private var lastGroup: String? {
        let visible = children.filter { $0.body != nil }
        guard let last = visible.last, visible.allSatisfy({ $0.kind == .container }) else { return body }
        return visible.count == 1 ? last.lastGroup : last.body
    }

    func narration() -> String? {
        let scope = focusedScope ?? self
        let pane = scope.kind == .conversation ? scope : scope.latest([.main]) ?? scope
        let selection = pane.latest([.conversation, .answer]) ?? pane
        var result: String?
        if selection.kind == .conversation {
            // A log often has a single wrapper around its rows. Never let the wrapper
            // replace the last structured message with the concatenated conversation.
            result = selection.latest([.answer])?.body ?? selection.latest([.message])?.body ?? selection.lastGroup
        }
        return (result ?? selection.body).map { String($0.prefix(6000)) }
    }
}

/// A value is fetched only after verifying the role, visibility, editability and viewport.
/// Keeping metadata separate lets tests drive the same bounded traversal as the AX adapter.
struct MakimaElement<Handle> {
    let role: String
    var semantics = ""
    var hidden = false
    var protected = false
    var editable = false
    var focused = false
    var frame: CGRect?
    var children: [Handle] = []
}

enum MakimaReader {
    private enum Failure: Error { case incomplete }

    static func read<Handle>(
        window: Handle, bounds: CGRect, describe: (Handle) -> MakimaElement<Handle>?,
        value: (Handle) -> String?, allowed: () -> Bool,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) -> String? {
        guard !bounds.isEmpty, !bounds.isInfinite, allowed() else { return nil }
        let deadline = now() + 0.8
        var remaining = 1000, characters = 32000
        func walk(_ item: Handle, _ clip: CGRect, _ depth: Int) throws -> MakimaNode? {
            guard remaining > 0, depth < 32, !Task.isCancelled, now() < deadline,
                  !remaining.isMultiple(of: 32) || allowed(),
                  let element = describe(item) else { throw Failure.incomplete }
            remaining -= 1
            if element.hidden { return nil }
            let role = element.role
            let kind = MakimaNode.classify(role: role, semantics: element.semantics,
                                         protected: element.protected || element.editable)
            guard kind != .excluded else {
                return element.focused ? MakimaNode(.excluded, focused: true) : nil
            }
            if let rect = element.frame, rect.isEmpty || !rect.intersects(clip) { return nil }
            if kind == .content, element.frame != nil, element.children.isEmpty,
               let text = value(item), !text.isEmpty {
                guard text.prefix(characters + 1).count <= characters else { throw Failure.incomplete }
                characters -= text.count
                return MakimaNode(.content, text, focused: element.focused)
            }
            var viewport = clip
            if role == "AXScrollArea" {
                guard let frame = element.frame else { return nil }
                viewport = clip.intersection(frame)
            }
            let children = try element.children.compactMap { try walk($0, viewport, depth + 1) }
            return MakimaNode(kind, "", children, focused: element.focused)
        }
        guard let tree = try? walk(window, bounds, 0), !Task.isCancelled, now() < deadline, allowed() else {
            return nil
        }
        return tree.narration()
    }
}

/// Inspect the composer without fetching values from any sibling.
struct MakimaControl {
    let role: String
    var subrole = ""
    var hidden = false
    var protected = false
    var editable = false
    var enabled = false
    var labels: [String] = []

    var safe: Bool {
        let kind = (role + " " + subrole).lowercased()
        return !role.isEmpty && !hidden && !protected && !kind.contains("secure") && !kind.contains("password")
    }

    static func sendButton<Handle: Equatable>(
        title: String?, field: Handle, siblings: [Handle], describe: (Handle) -> Self?
    ) -> Handle? {
        guard title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
              siblings.count <= 16, siblings.filter({ $0 == field }).count == 1 else { return nil }
        var result: Handle?
        for sibling in siblings where sibling != field {
            guard let item = describe(sibling), item.safe, !item.editable,
                  !["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(item.role)
            else { return nil }
            guard item.role == "AXButton" else { continue }
            let names = item.labels.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
            guard !names.isEmpty else { return nil }
            let send = names.filter { $0 == "send" || $0 == "send message" }
            guard !send.isEmpty else { continue }
            guard send.count == names.count, result == nil, item.enabled else { return nil }
            result = sibling
        }
        return result
    }
}

struct MakimaFocus: Equatable, @unchecked Sendable {
    let pid: pid_t
    let window: AXUIElement
    let field: AXUIElement
    let title: String?
    let role: String
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pid == rhs.pid && lhs.title == rhs.title && lhs.role == rhs.role
            && CFEqual(lhs.window, rhs.window) && CFEqual(lhs.field, rhs.field)
    }

    static func allowed(session: [String: Any]?, trusted: Bool, secureInput: Bool) -> Bool {
        trusted && !secureInput && session?["kCGSSessionOnConsoleKey"] as? Bool == true
            && session?["kCGSessionLoginDoneKey"] as? Bool == true
            && session?["CGSSessionScreenIsLocked"] as? Bool != true
    }

    static var unlocked: Bool {
        allowed(session: CGSessionCopyCurrentDictionary() as? [String: Any],
                trusted: AXIsProcessTrusted(), secureInput: IsSecureEventInputEnabled())
    }

    static func eligible(bundle: String, excluded: [String]) -> Bool {
        let id = bundle.lowercased()
        return !id.isEmpty && !(excluded + ["com.apple.loginwindow"]).contains {
            let blocked = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !blocked.isEmpty && (id == blocked || id.hasPrefix(blocked + "."))
        }
    }

    private static func belongs(_ item: AXUIElement, to window: AXUIElement, pid: pid_t) -> Bool {
        var owner: pid_t = 0
        guard AXUIElementGetPid(item, &owner) == .success, owner == pid else { return false }
        AXUIElementSetMessagingTimeout(item, 0.04)
        if CFEqual(item, window) { return true }
        guard let parent = ScreenContext.element(item, kAXWindowAttribute) else { return false }
        return CFEqual(parent, window)
    }

    private static func control(_ item: AXUIElement) -> MakimaControl? {
        let values = ScreenContext.attributes(item, [kAXRoleAttribute, kAXSubroleAttribute,
            "AXHidden", "AXProtectedContent", "AXEditable", kAXEnabledAttribute])
        guard values.count == 6, let role = values[0] as? String else { return nil }
        return MakimaControl(role: role, subrole: values[1] as? String ?? "",
                           hidden: values[2] as? Bool == true, protected: values[3] as? Bool == true,
                           editable: values[4] as? Bool == true, enabled: values[5] as? Bool == true)
    }

    static func capture(excluded: [String]) -> Self? {
        guard unlocked, let app = NSWorkspace.shared.frontmostApplication,
              let bundle = app.bundleIdentifier,
              eligible(bundle: bundle, excluded: excluded) else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        // The user can try an app launcher while looking at its settings.
        // Never read or edit Yap itself, or run a command from a field being edited.
        if app.processIdentifier == getpid() {
            guard let window = NSApp.keyWindow, !window.isMiniaturized,
                  !(window.firstResponder is NSTextView) else { return nil }
            return Self(pid: getpid(), window: root, field: root,
                        title: String(window.windowNumber), role: "Yap")
        }
        AXUIElementSetMessagingTimeout(root, 0.04)
        guard let window = ScreenContext.element(root, kAXFocusedWindowAttribute),
              let field = ScreenContext.element(root, kAXFocusedUIElementAttribute),
              belongs(window, to: window, pid: app.processIdentifier),
              belongs(field, to: window, pid: app.processIdentifier),
              let control = control(field), control.safe,
              ScreenContext.attribute(window, kAXMinimizedAttribute) as? Bool != true else { return nil }
        return Self(pid: app.processIdentifier, window: window, field: field,
                    title: ScreenContext.string(window, kAXTitleAttribute), role: control.role)
    }

    var appLaunchOnly: Bool { pid == getpid() }

    func editorValue() -> String? {
        var writable = DarwinBoolean(false)
        guard Self.unlocked, ["AXTextField", "AXTextArea"].contains(role),
              Self.belongs(field, to: window, pid: pid),
              let control = Self.control(field), control.role == role, control.safe, control.enabled,
              ScreenContext.attribute(field, kAXFocusedAttribute) as? Bool == true,
              AXUIElementIsAttributeSettable(field, kAXValueAttribute as CFString, &writable) == .success,
              writable.boolValue else { return nil }
        return ScreenContext.string(field, kAXValueAttribute)
    }

    func visibleNarration() async -> String? {
        guard Self.unlocked, !Task.isCancelled,
              let bounds = ScreenContext.frame(position: ScreenContext.attribute(window, kAXPositionAttribute),
                                               size: ScreenContext.attribute(window, kAXSizeAttribute)) else { return nil }
        return MakimaReader.read(window: window, bounds: bounds, describe: { item in
            AXUIElementSetMessagingTimeout(item, 0.04)
            let values = ScreenContext.attributes(item, [kAXRoleAttribute, kAXSubroleAttribute, "AXRoleDescription",
                "AXARIARole", "AXHidden", "AXProtectedContent", kAXPositionAttribute, kAXSizeAttribute,
                kAXChildrenAttribute, kAXDescriptionAttribute, "AXEditable"])
            guard values.count == 11, let role = values[0] as? String else { return nil }
            let semantics = [values[1], values[2], values[3], role == "AXGroup" ? values[9] : nil]
                .compactMap { $0 as? String }.joined(separator: " ")
            return MakimaElement(role: role, semantics: semantics, hidden: values[4] as? Bool == true,
                               protected: values[5] as? Bool == true, editable: values[10] as? Bool == true,
                               focused: CFEqual(item, field),
                               frame: ScreenContext.frame(position: values[6], size: values[7]),
                               children: values[8] as? [AXUIElement] ?? [])
        }, value: { item in
            ScreenContext.string(item, kAXValueAttribute) ?? ScreenContext.string(item, kAXTitleAttribute)
        }, allowed: { Self.unlocked })
    }
}

extension MakimaFocus: MakimaTarget {
    func insert(_ body: String) -> Bool {
        guard Self.unlocked, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        return AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, body as CFString) == .success
    }

    func press(_ button: AXUIElement) -> Bool {
        guard Self.belongs(button, to: window, pid: pid), Self.unlocked,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
    }

    /// Never type globally or simulate Return. Support only an unambiguous sibling Send button.
    func sendButton() -> AXUIElement? {
        guard Self.unlocked, let parent = ScreenContext.element(field, kAXParentAttribute),
              Self.belongs(parent, to: window, pid: pid),
              let siblings = ScreenContext.attribute(parent, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        return MakimaControl.sendButton(title: title, field: field, siblings: siblings) { sibling in
            guard Self.belongs(sibling, to: window, pid: pid), var item = Self.control(sibling) else { return nil }
            if item.safe && item.role == "AXButton" {
                item.labels = ScreenContext.attributes(sibling, [kAXTitleAttribute, kAXDescriptionAttribute])
                    .compactMap { $0 as? String }
            }
            return item
        }
    }
}
