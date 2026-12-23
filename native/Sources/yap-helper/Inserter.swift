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
        /// No text input was focused and auto-copy is disabled; clipboard was left untouched.
        case notInserted = "not_inserted"
        /// Focus was ambiguous: posted Cmd+V with a promised pasteboard to see whether an app reads it.
        case probing
        /// Streamed directly into the focused input via "Type as you speak" (clipboard untouched).
        case liveTyped = "live_typed"
        /// Live dictation was held on focus loss and parked waiting for the user to return.
        case parked = "parked"
    }

    static let textRoles: Set<String> = [
        kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField",
    ]

    /// Roles that can host an editable region the accessibility tree does not describe.
    private static let ambiguousRoles: Set<String> = [
        "AXWebArea", kAXGroupRole, kAXScrollAreaRole, kAXWindowRole, kAXApplicationRole,
        kAXUnknownRole, kAXLayoutAreaRole, kAXSplitGroupRole, "",
    ]

    static func focus() -> Focus {
        focus(for: focusedElement(), bundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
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
        fileprivate var armedOwner: PromisedPasteOwner?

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

    /// Resolves `Focus` for a captured `FocusSnapshot` without touching the clipboard.
    static func resolveFocus(for snapshot: FocusSnapshot?, config: Config) -> Focus {
        switch config.paste {
        case .clipboard: return .none
        case .always: return .text
        case .auto:
            guard AXIsProcessTrusted() else { return .none }
            return focus(for: snapshot?.element, bundleID: snapshot?.bundleID)
        }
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
        // If a prior dictation's clipboard restore is still in flight, inherit its original
        // snapshot instead of prematurely restoring the old clipboard while an app may still paste.
        let inheritedSnapshot = PromisedPasteCoordinator.claimPendingSnapshot(for: pasteboard)
        let trusted = AXIsProcessTrusted()
        let snapshot = captureFocusSnapshot()

        let resolvedFocus: Focus
        switch config.paste {
        case .clipboard: resolvedFocus = .none
        case .always: resolvedFocus = .text
        case .auto: resolvedFocus = trusted ? focus(for: snapshot?.element, bundleID: snapshot?.bundleID) : .none
        }

        let initialChangeCount = pasteboard.changeCount
        let needsSnapshot = trusted && ((resolvedFocus == .text && config.restoreClipboard) || resolvedFocus == .unknown)
        let pbSnapshot: PasteboardSnapshot? = needsSnapshot ? (inheritedSnapshot ?? PasteboardSnapshot(pasteboard)) : nil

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
        _ text: String, prepared: PreparedDelivery, config: Config, pressReturn: Bool = false,
        preformattedPasteText: String? = nil
    ) -> Bool {
        guard !text.isEmpty, prepared.trusted, prepared.focus != .none else { return false }
        guard sameFrontmostApp(as: prepared.targetSnapshot) else { return false }

        let pasteboard = NSPasteboard.general
        let currentCount = pasteboard.changeCount
        let untouched = (currentCount == prepared.initialChangeCount)
            || (prepared.armedChangeCount != nil && currentCount == prepared.armedChangeCount)
        guard untouched else { return false }

        let pasted = preformattedPasteText ?? (config.trailingSpace && !pressReturn ? text + " " : text)
        if prepared.armedText == pasted, prepared.armedChangeCount == currentCount {
            return true
        }
        // Always materialize the string eagerly in pboard so busy Electron/Chromium apps never
        // stall waiting on a lazy promise callback and never race with premature restore.
        prepared.armedOwner = nil
        write(pasted, to: pasteboard, transient: prepared.pasteboardSnapshot != nil)
        prepared.armedText = pasted
        prepared.armedChangeCount = pasteboard.changeCount
        return true
    }

    /// Restores the snapshotted clipboard if `preArm()` wrote speculative text for a take that was
    /// cancelled (`Esc`), paused, or produced empty text.
    static func disarm(_ prepared: PreparedDelivery?) {
        guard let prepared, let armedCount = prepared.armedChangeCount else { return }
        let owner = prepared.armedOwner
        prepared.armedText = nil
        prepared.armedChangeCount = nil
        prepared.armedOwner = nil
        let pasteboard = NSPasteboard.general
        guard !(owner?.ownershipLost ?? false), pasteboard.changeCount == armedCount else { return }
        if let snapshot = prepared.pasteboardSnapshot {
            snapshot.restore(to: pasteboard)
        }
    }

    /// Pastes or copies `text`. With `pressReturn`, a pasted message is also sent — but only if
    /// focus is still on the captured target app and element (never into a switched app/chat).
    /// When `prepared` was captured at `keyDown` (and optionally pre-armed during speculative flush),
    /// skips redundant AX focus IPC, clipboard snapshotting, and pasteboard writes on key-up.
    /// When `focus == .unknown` (ambiguous app/window), posts Cmd+V with a promised pasteboard and
    /// calls `onUnknownOutcome` once we confirm whether the frontmost app consumed the paste or
    /// fell back to copied / notInserted.
    /// Executes a standalone voice-command keyboard action (e.g. "send message" with no preceding
    /// text, or "undo that") if Accessibility is trusted and focus has not switched away.
    @discardableResult
    static func performAction(
        _ action: PostPasteAction, expectedFocus: FocusSnapshot? = nil
    ) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        if let expectedFocus, !matchesFocusSnapshot(expectedFocus) {
            Log.info("voice command suppressed: focus moved before action")
            return false
        }
        return dispatchAction(action)
    }

    @discardableResult
    fileprivate static func dispatchAction(_ action: PostPasteAction) -> Bool {
        switch action.action {
        case .pressReturn:
            postKey(CGKeyCode(kVK_Return), flags: [])
            return true
        case .pressCmdReturn:
            postKey(CGKeyCode(kVK_Return), flags: .maskCommand)
            return true
        case .undo:
            postKey(CGKeyCode(kVK_ANSI_Z), flags: .maskCommand)
            return true
        case .copy:
            postKey(CGKeyCode(kVK_ANSI_C), flags: .maskCommand)
            return true
        case .selectAll:
            postKey(CGKeyCode(kVK_ANSI_A), flags: .maskCommand)
            return true
        case .clearField:
            postKey(CGKeyCode(kVK_ANSI_A), flags: .maskCommand)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
                postKey(CGKeyCode(kVK_Delete), flags: [])
            }
            return true
        case .keyCombo:
            guard let stroke = ShortcutKeyParser.parse(action.shortcut) else {
                Log.info("voice command: invalid shortcut \"\(action.shortcut ?? "")\"")
                return false
            }
            postKey(stroke.keyCode, flags: stroke.flags)
            return true
        case .hook:
            // Event hooks are dispatched by the app after delivery; nothing to type.
            return false
        }
    }

    static func deliver(
        _ text: String, config: Config, pressReturn: Bool = false,
        postPasteAction: PostPasteAction? = nil,
        preformattedPasteText: String? = nil,
        targetSnapshot: FocusSnapshot? = nil, prepared: PreparedDelivery? = nil,
        onUnknownOutcome: ((Delivery) -> Void)? = nil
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
            if config.paste == .clipboard || config.autoCopyWhenNoField {
                write(text, to: pasteboard, transient: false)
                return (.copied, false)
            }
            return (.notInserted, false)
        }

        let requestedAction: PostPasteAction? = postPasteAction ?? (pressReturn ? .pressReturn : nil)
        let canRunAction = requestedAction != nil && (effectiveTarget.map(matchesFocusSnapshot) ?? true)
        if requestedAction != nil && !canRunAction {
            Log.info("auto-action suppressed: focus moved before paste")
        }
        let effectiveAction: PostPasteAction? = canRunAction ? requestedAction : nil
        let suppressesTrailing = effectiveAction?.action.suppressesTrailingSpace ?? false
        let pasted = preformattedPasteText ?? (config.trailingSpace && !suppressesTrailing ? text + " " : text)

        // Ambiguous focus (e.g. non-text browser/Electron/desktop window vs terminal):
        // Probe with a promised pasteboard + Cmd+V so we know for certain whether the frontmost
        // app actually consumed the paste instead of silently dropping it.
        if focus == .unknown {
            let inheritedSnapshot = PromisedPasteCoordinator.claimPendingSnapshot(for: pasteboard)
            let snapshot: PasteboardSnapshot?
            if let inheritedSnapshot {
                snapshot = inheritedSnapshot
            } else if let prepared,
                (pasteboard.changeCount == prepared.initialChangeCount
                    || (prepared.armedChangeCount != nil && pasteboard.changeCount == prepared.armedChangeCount))
            {
                snapshot = prepared.pasteboardSnapshot
            } else {
                snapshot = PasteboardSnapshot(pasteboard)
            }
            prepared?.armedText = nil
            prepared?.armedChangeCount = nil
            prepared?.armedOwner = nil

            let owner = PromisedPasteOwner(text: pasted)
            owner.publish(to: pasteboard)
            let changeCount = pasteboard.changeCount
            owner.markInjected()
            postKey(keyCodeForV(), flags: .maskCommand)

            let expectedFocus = effectiveAction != nil ? (effectiveTarget ?? captureFocusSnapshot()) : nil
            PromisedPasteCoordinator.trackUnknownProbe(
                owner: owner,
                pasteboard: pasteboard,
                changeCount: changeCount,
                snapshot: snapshot,
                rawText: text,
                restoreOnPaste: config.restoreClipboard,
                autoCopyWhenNoField: config.autoCopyWhenNoField,
                postPasteAction: effectiveAction,
                expectedFocus: expectedFocus,
                onOutcome: onUnknownOutcome)
            return (.probing, effectiveAction != nil)
        }

        let restore = focus == .text && config.restoreClipboard

        // Fast path 1: Pre-Armed clipboard already contains the exact materialized payload (~0.064 ms total!).
        let snapshot: PasteboardSnapshot?
        let changeCount: Int
        if sameApp, let prepared,
            prepared.armedText == pasted,
            let armedCount = prepared.armedChangeCount,
            pasteboard.changeCount == armedCount,
            (!restore || prepared.pasteboardSnapshot != nil)
        {
            snapshot = restore ? prepared.pasteboardSnapshot : nil
            changeCount = armedCount
            prepared.armedText = nil
            prepared.armedChangeCount = nil
            prepared.armedOwner = nil
        } else {
            // Inherit any in-flight restore snapshot without prematurely putting old media back
            // onto the pasteboard between back-to-back dictations.
            let inheritedSnapshot = PromisedPasteCoordinator.claimPendingSnapshot(for: pasteboard)
            // Fast path 2: Reuse keyDown clipboard snapshot if clipboard wasn't modified mid-take.
            if restore, let inheritedSnapshot {
                snapshot = inheritedSnapshot
            } else if let prepared, restore,
                (pasteboard.changeCount == prepared.initialChangeCount
                    || (prepared.armedChangeCount != nil && pasteboard.changeCount == prepared.armedChangeCount))
            {
                snapshot = prepared.pasteboardSnapshot
            } else {
                snapshot = restore ? PasteboardSnapshot(pasteboard) : nil
            }
            prepared?.armedText = nil
            prepared?.armedChangeCount = nil
            prepared?.armedOwner = nil
            // Write eagerly to pboard (never a lazy promise for confirmed `.text` focus) so
            // Electron/Chromium apps (T3 Code, Slack, Chrome, VS Code) always read the dictated
            // text immediately, even under heavy renderer load or with clipboard managers running.
            write(pasted, to: pasteboard, transient: snapshot != nil)
            changeCount = pasteboard.changeCount
        }

        postKey(keyCodeForV(), flags: .maskCommand)

        let expectedFocus = effectiveAction != nil ? (effectiveTarget ?? captureFocusSnapshot()) : nil
        if let snapshot {
            // Hold Yap's text on the pasteboard for at least 450 ms before restoring the user's
            // previous clipboard, so slow/busy Electron/Chromium renderers never race and paste
            // the restored previous clipboard instead of the dictation!
            PromisedPasteCoordinator.trackEagerRestore(
                pasteboard: pasteboard,
                changeCount: changeCount,
                snapshot: snapshot,
                postPasteAction: effectiveAction,
                expectedFocus: expectedFocus)
            return (.pasted, effectiveAction != nil)
        }

        if let effectiveAction {
            // Non-restoring paste: give target app time to insert before post-paste action.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                if let expectedFocus, !matchesFocusSnapshot(expectedFocus) {
                    Log.info("auto-action suppressed: focus moved before action")
                    return
                }
                _ = dispatchAction(effectiveAction)
            }
        }
        return (.pastedAndCopied, effectiveAction != nil)
    }

    // MARK: - Accessibility

    private static func sameFrontmostApp(as snapshot: FocusSnapshot?) -> Bool {
        guard let snapshot, let front = NSWorkspace.shared.frontmostApplication else { return false }
        return front.processIdentifier == snapshot.pid
    }

    private static func focus(for element: AXUIElement?, bundleID: String? = nil) -> Focus {
        guard let element else {
            return bundleID == "com.apple.finder" ? .none : .unknown
        }
        let role = stringAttribute(element, kAXRoleAttribute) ?? ""
        if textRoles.contains(role) { return .text }

        var settable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success,
            settable.boolValue
        {
            return .text
        }
        if bundleID == "com.apple.finder" { return .none }
        return ambiguousRoles.contains(role) ? .unknown : .none
    }

    /// Captures the currently focused AX element for `pid` (with a bounded messaging timeout).
    static func captureFocusedElement(for pid: pid_t, timeout: Float = 0.2) -> AXUIElement? {
        guard AXIsProcessTrusted() else { return nil }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, timeout)
        if let el = elementAttribute(appElement, kAXFocusedUIElementAttribute) {
            return el
        }
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, timeout)
        if let el = elementAttribute(systemWide, kAXFocusedUIElementAttribute) {
            var elPID: pid_t = 0
            if AXUIElementGetPid(el, &elPID) == .success, elPID == pid {
                return el
            }
        }
        return nil
    }

    /// Reads positive-proof accessibility signals for a focus snapshot to decide whether Live
    /// Dictation may safely send bare keystrokes. NEVER trusts `config.paste == .always` without
    /// positive proof, and NEVER allows `AXSecureTextField` or `.unknown` focus.
    static func liveTypingFocusSignals(for snapshot: FocusSnapshot?, config: Config) -> LiveTypingFocusSignals {
        let trusted = AXIsProcessTrusted()
        guard trusted, let snapshot else {
            return LiveTypingFocusSignals(
                axTrusted: trusted,
                pasteMode: config.paste,
                bundleID: snapshot?.bundleID,
                role: nil,
                subrole: nil,
                selectedTextSettable: false,
                axEditable: false,
                isChromiumOrElectron: false
            )
        }
        let isChromium = ScreenContext.isElectronOrChromium(pid: snapshot.pid)
            || ScreenContext.isElectronOrChromium(bundleID: snapshot.bundleID)

        guard let element = snapshot.element else {
            return LiveTypingFocusSignals(
                axTrusted: true,
                pasteMode: config.paste,
                bundleID: snapshot.bundleID,
                role: nil,
                subrole: nil,
                selectedTextSettable: false,
                axEditable: false,
                isChromiumOrElectron: isChromium
            )
        }

        AXUIElementSetMessagingTimeout(element, 0.2)
        let role = stringAttribute(element, kAXRoleAttribute)
        let subrole = stringAttribute(element, kAXSubroleAttribute)
        var settable = DarwinBoolean(false)
        let selectedTextSettable =
            AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success
            && settable.boolValue

        var editableRef: CFTypeRef?
        let axEditable: Bool
        if AXUIElementCopyAttributeValue(element, "AXEditable" as CFString, &editableRef) == .success {
            axEditable = (editableRef as? Bool) == true || (editableRef as? NSNumber)?.boolValue == true
        } else {
            axEditable = false
        }

        return LiveTypingFocusSignals(
            axTrusted: true,
            pasteMode: config.paste,
            bundleID: snapshot.bundleID,
            role: role,
            subrole: subrole,
            selectedTextSettable: selectedTextSettable,
            axEditable: axEditable,
            isChromiumOrElectron: isChromium
        )
    }

    static func liveTypingFocusProof(for snapshot: FocusSnapshot?, config: Config) -> LiveTypingFocusProof {
        let proof = LiveTypingFocusProof.evaluate(liveTypingFocusSignals(for: snapshot, config: config))
        guard proof.isProven, LiveDraftEdit.requiresVerifiedTail(snapshot?.bundleID) else { return proof }
        guard let element = snapshot?.element, LiveDraftEdit.Field.read(element)?.caretAtEnd == true,
              LiveDraftEdit.Field.canSelect(in: element) else {
            return .unproven(reason: "unverifiable_composer")
        }
        return proof
    }

    /// Text immediately before the caret in the currently focused element plus the selection
    /// length, or `nil` when unreadable (no AX trust, secure field, no value/selection range).
    /// Safe to call off the main thread; used only after delivery (never on the key-up path).
    static func readTextBeforeCaret() -> (text: String, selectionLength: Int)? {
        guard AXIsProcessTrusted(), let element = focusedElement() else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.15)
        if let role = stringAttribute(element, kAXRoleAttribute), role == "AXSecureTextField" { return nil }
        if let subrole = stringAttribute(element, kAXSubroleAttribute), subrole == "AXSecureTextField" { return nil }
        guard let value = stringAttribute(element, kAXValueAttribute) else { return nil }
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rangeRef, CFGetTypeID(rangeRef) == AXValueGetTypeID()
        else { return nil }
        var range = CFRange()
        guard AXValueGetValue(rangeRef as! AXValue, .cfRange, &range) else { return nil }
        let ns = value as NSString
        guard range.location >= 0, range.location <= ns.length else { return nil }
        return (ns.substring(to: range.location), max(0, range.length))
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

    /// Concealment markers declared alongside transient promised pastes so clipboard managers
    /// (Maccy, Paste, Raycast) skip dictation text.
    /// Adapted from Handy (https://github.com/cjpais/Handy, src-tauri/src/paste_tx/macos.rs, MIT).
    private static let concealmentTypes: [NSPasteboard.PasteboardType] = [
        NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
        NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
        NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"),
    ]

    /// Informal `NSPasteboardOwner` that publishes a lazy string promise on the general pasteboard.
    /// When the target app actually consumes `Cmd+V`, AppKit invokes `pasteboard(_:provideDataForType:)`
    /// on the main run loop — giving us an exact read receipt so clipboard restoration and auto-send
    /// do not rely on blind fixed timers.
    /// Adapted from Handy (https://github.com/cjpais/Handy, src-tauri/src/paste_tx/macos.rs, MIT).
    fileprivate final class PromisedPasteOwner: NSObject {
        let text: String
        private(set) var ownershipLost = false
        private(set) var injectedAt: TimeInterval?
        private(set) var receiptAfterInjection = false
        var onTextReceipt: (() -> Void)?

        init(text: String) {
            self.text = text
        }

        func publish(to pasteboard: NSPasteboard) {
            let types = [NSPasteboard.PasteboardType.string] + Inserter.concealmentTypes
            pasteboard.declareTypes(types, owner: self)
        }

        func markInjected() {
            injectedAt = ProcessInfo.processInfo.systemUptime
        }

        @objc func pasteboard(_ sender: NSPasteboard, provideDataForType type: NSPasteboard.PasteboardType) {
            if type == .string {
                sender.setString(text, forType: .string)
                if injectedAt != nil {
                    receiptAfterInjection = true
                    onTextReceipt?()
                }
            } else {
                sender.setData(Data(), forType: type)
            }
        }

        @objc func pasteboardChangedOwner(_ sender: NSPasteboard) {
            ownershipLost = true
        }
    }

    /// Coordinates one active promised-paste transaction on the main thread:
    /// restores the user's previous clipboard shortly after the target app reads `.string`
    /// (60 ms quiet window) or at a 1.0 s safety ceiling, guarded by `changeCount`.
    /// Adapted from Handy (https://github.com/cjpais/Handy, src-tauri/src/paste_tx/macos.rs, MIT).
    fileprivate enum PromisedPasteCoordinator {
        private enum Mode {
            case restoreAfterPaste(snapshot: PasteboardSnapshot)
            case unknownProbe(
                snapshot: PasteboardSnapshot?,
                rawText: String,
                restoreOnPaste: Bool,
                autoCopyWhenNoField: Bool,
                onOutcome: ((Delivery) -> Void)?
            )
        }

        private final class Pending {
            let owner: PromisedPasteOwner?
            let pasteboard: NSPasteboard
            let changeCount: Int
            let mode: Mode
            let postPasteAction: PostPasteAction?
            let expectedFocus: FocusSnapshot?
            let injectedAt: TimeInterval
            var settled = false
            var returnSent = false
            var settleWork: DispatchWorkItem?
            var deadlineWork: DispatchWorkItem?
            var returnWork: DispatchWorkItem?

            init(
                owner: PromisedPasteOwner?, pasteboard: NSPasteboard, changeCount: Int,
                mode: Mode, postPasteAction: PostPasteAction?, expectedFocus: FocusSnapshot?
            ) {
                self.owner = owner
                self.pasteboard = pasteboard
                self.changeCount = changeCount
                self.mode = mode
                self.postPasteAction = postPasteAction
                self.expectedFocus = expectedFocus
                self.injectedAt = ProcessInfo.processInfo.systemUptime
            }
        }

        /// Minimum time (seconds) dictated text stays on the pasteboard after `Cmd+V` before
        /// restoring the user's previous clipboard. Prevents busy Electron/Chromium renderers
        /// (especially under heavy background load like Ambient finalization) from pasting the
        /// restored previous clipboard instead of the dictation.
        static let minRestoreHoldSeconds: TimeInterval = 1.2
        /// Extra safety hold when restoring an image/file clipboard so a slow renderer under load
        /// never pastes a previous screenshot instead of the dictated text.
        static let imageRestoreHoldSeconds: TimeInterval = 2.0

        private static var current: Pending?

        static func flushPending() {
            guard let pending = current else { return }
            settle(pending)
        }

        /// Cancels any active restore transaction without prematurely restoring the old clipboard
        /// (preventing back-to-back dictations from putting an old image back while the first paste
        /// is still being read by a busy Electron app). Returns the original user clipboard snapshot
        /// if the pasteboard is still untouched since Yap wrote it.
        static func claimPendingSnapshot(for pasteboard: NSPasteboard) -> PasteboardSnapshot? {
            guard let pending = current, !pending.settled else { return nil }
            pending.settled = true
            pending.settleWork?.cancel()
            pending.deadlineWork?.cancel()
            pending.returnWork?.cancel()
            pending.owner?.onTextReceipt = nil
            current = nil

            let stillOurs = !(pending.owner?.ownershipLost ?? false)
                && pending.pasteboard === pasteboard
                && pasteboard.changeCount == pending.changeCount
            guard stillOurs else { return nil }
            switch pending.mode {
            case .restoreAfterPaste(let snapshot):
                return snapshot
            case .unknownProbe(let snapshot, _, _, _, let onOutcome):
                if pending.owner?.receiptAfterInjection == true {
                    onOutcome?(.pasted)
                }
                return snapshot
            }
        }

        /// Tracks an eagerly materialized `.text` paste, restoring the user's previous clipboard
        /// after `minRestoreHoldSeconds` (and firing any `postPasteAction` after 160 ms).
        static func trackEagerRestore(
            pasteboard: NSPasteboard, changeCount: Int,
            snapshot: PasteboardSnapshot, postPasteAction: PostPasteAction?, expectedFocus: FocusSnapshot?
        ) {
            flushPending()
            let pending = Pending(
                owner: nil, pasteboard: pasteboard, changeCount: changeCount,
                mode: .restoreAfterPaste(snapshot: snapshot),
                postPasteAction: postPasteAction, expectedFocus: expectedFocus)
            current = pending

            if let action = postPasteAction {
                let rw = DispatchWorkItem { [weak pending] in
                    guard let pending, !pending.returnSent else { return }
                    pending.returnSent = true
                    if let expected = pending.expectedFocus, !Inserter.matchesFocusSnapshot(expected) {
                        Log.info("auto-action suppressed: focus moved before action")
                        return
                    }
                    _ = Inserter.dispatchAction(action)
                }
                pending.returnWork = rw
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: rw)
            }

            let dw = DispatchWorkItem { [weak pending] in
                guard let pending else { return }
                settle(pending)
            }
            pending.deadlineWork = dw
            let holdSeconds = snapshot.containsMedia ? imageRestoreHoldSeconds : minRestoreHoldSeconds
            DispatchQueue.main.asyncAfter(deadline: .now() + holdSeconds, execute: dw)
        }

        static func track(
            owner: PromisedPasteOwner, pasteboard: NSPasteboard, changeCount: Int,
            snapshot: PasteboardSnapshot, postPasteAction: PostPasteAction?, expectedFocus: FocusSnapshot?
        ) {
            flushPending()
            let pending = Pending(
                owner: owner, pasteboard: pasteboard, changeCount: changeCount,
                mode: .restoreAfterPaste(snapshot: snapshot),
                postPasteAction: postPasteAction, expectedFocus: expectedFocus)
            current = pending

            owner.onTextReceipt = { [weak pending] in
                guard let pending, !pending.settled else { return }
                // Target app read the pasted string: schedule post-paste action (if enabled) and quick restore.
                if let action = pending.postPasteAction, !pending.returnSent {
                    pending.returnWork?.cancel()
                    let rw = DispatchWorkItem { [weak pending] in
                        guard let pending, !pending.returnSent else { return }
                        pending.returnSent = true
                        if let expected = pending.expectedFocus, !Inserter.matchesFocusSnapshot(expected) {
                            Log.info("auto-action suppressed: focus moved before action")
                            return
                        }
                        _ = Inserter.dispatchAction(action)
                    }
                    pending.returnWork = rw
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: rw)
                }
                pending.settleWork?.cancel()
                pending.deadlineWork?.cancel()
                let sw = DispatchWorkItem { [weak pending] in
                    guard let pending else { return }
                    settle(pending)
                }
                pending.settleWork = sw
                let elapsed = ProcessInfo.processInfo.systemUptime - pending.injectedAt
                let delay = max(0.15, minRestoreHoldSeconds - elapsed)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: sw)
            }

            // Fallback action timer if target app does not trigger a lazy receipt cleanly.
            if let action = postPasteAction {
                let rw = DispatchWorkItem { [weak pending] in
                    guard let pending, !pending.returnSent else { return }
                    pending.returnSent = true
                    if let expected = pending.expectedFocus, !Inserter.matchesFocusSnapshot(expected) {
                        Log.info("auto-action suppressed: focus moved before action")
                        return
                    }
                    _ = Inserter.dispatchAction(action)
                }
                pending.returnWork = rw
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: rw)
            }

            // Safety ceiling (1.0 s) so slow Electron apps finish pasting without hanging restore.
            let dw = DispatchWorkItem { [weak pending] in
                guard let pending else { return }
                settle(pending)
            }
            pending.deadlineWork = dw
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: dw)
        }

        static func trackUnknownProbe(
            owner: PromisedPasteOwner,
            pasteboard: NSPasteboard,
            changeCount: Int,
            snapshot: PasteboardSnapshot?,
            rawText: String,
            restoreOnPaste: Bool,
            autoCopyWhenNoField: Bool,
            postPasteAction: PostPasteAction?,
            expectedFocus: FocusSnapshot?,
            onOutcome: ((Delivery) -> Void)?
        ) {
            flushPending()
            let pending = Pending(
                owner: owner,
                pasteboard: pasteboard,
                changeCount: changeCount,
                mode: .unknownProbe(
                    snapshot: snapshot,
                    rawText: rawText,
                    restoreOnPaste: restoreOnPaste,
                    autoCopyWhenNoField: autoCopyWhenNoField,
                    onOutcome: onOutcome
                ),
                postPasteAction: postPasteAction,
                expectedFocus: expectedFocus
            )
            current = pending

            owner.onTextReceipt = { [weak pending] in
                guard let pending, !pending.settled else { return }
                if let action = pending.postPasteAction, !pending.returnSent {
                    pending.returnWork?.cancel()
                    let rw = DispatchWorkItem { [weak pending] in
                        guard let pending, !pending.returnSent else { return }
                        pending.returnSent = true
                        if let expected = pending.expectedFocus, !Inserter.matchesFocusSnapshot(expected) {
                            Log.info("auto-action suppressed: focus moved before action")
                            return
                        }
                        _ = Inserter.dispatchAction(action)
                    }
                    pending.returnWork = rw
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: rw)
                }
                pending.settleWork?.cancel()
                pending.deadlineWork?.cancel()
                let sw = DispatchWorkItem { [weak pending] in
                    guard let pending else { return }
                    settle(pending)
                }
                pending.settleWork = sw
                // Enforce minimum hold floor so early reads by clipboard managers / Universal
                // Clipboard never restore the previous clipboard before the target app pastes.
                let elapsed = ProcessInfo.processInfo.systemUptime - pending.injectedAt
                let holdFloor = (snapshot?.containsMedia == true) ? imageRestoreHoldSeconds : minRestoreHoldSeconds
                let delay = max(0.15, holdFloor - elapsed)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: sw)
            }

            // Hold long enough for busy Electron/Chromium windows (especially when restoring media).
            let dw = DispatchWorkItem { [weak pending] in
                guard let pending else { return }
                settle(pending)
            }
            pending.deadlineWork = dw
            let probeDeadline = (snapshot?.containsMedia == true) ? imageRestoreHoldSeconds : minRestoreHoldSeconds
            DispatchQueue.main.asyncAfter(deadline: .now() + probeDeadline, execute: dw)
        }

        private static func settle(_ pending: Pending) {
            guard !pending.settled else { return }
            pending.settled = true
            pending.settleWork?.cancel()
            pending.deadlineWork?.cancel()
            pending.owner?.onTextReceipt = nil
            if current === pending { current = nil }

            let stillOurs = !(pending.owner?.ownershipLost ?? false) && pending.pasteboard.changeCount == pending.changeCount
            switch pending.mode {
            case .restoreAfterPaste(let snapshot):
                if stillOurs {
                    snapshot.restore(to: pending.pasteboard)
                }
            case .unknownProbe(let snapshot, let rawText, let restoreOnPaste, let autoCopyWhenNoField, let onOutcome):
                if pending.owner?.receiptAfterInjection == true {
                    if restoreOnPaste, stillOurs, let snapshot {
                        snapshot.restore(to: pending.pasteboard)
                    } else if !restoreOnPaste, stillOurs, let owner = pending.owner {
                        // Rewrite cleanly without transient markers so clipboard managers keep it if desired.
                        Inserter.write(owner.text, to: pending.pasteboard, transient: false)
                    }
                    onOutcome?(restoreOnPaste ? .pasted : .pastedAndCopied)
                } else {
                    pending.returnWork?.cancel()
                    if autoCopyWhenNoField {
                        if stillOurs {
                            Inserter.write(rawText, to: pending.pasteboard, transient: false)
                        }
                        onOutcome?(.copied)
                    } else {
                        if stillOurs {
                            if let snapshot {
                                snapshot.restore(to: pending.pasteboard)
                            } else {
                                pending.pasteboard.clearContents()
                            }
                        }
                        onOutcome?(.notInserted)
                    }
                }
            }
        }
    }

    static func copyPlainText(_ text: String, transient: Bool = false) {
        write(text, to: NSPasteboard.general, transient: transient)
    }

    static func capturePasteboardSnapshot() -> PasteboardSnapshot? {
        PasteboardSnapshot(NSPasteboard.general)
    }

    private static func write(_ text: String, to pasteboard: NSPasteboard, transient: Bool) {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if transient {
            // nspasteboard.org marker: clipboard managers skip entries that are about to be replaced.
            for type in concealmentTypes {
                item.setData(Data(), forType: type)
            }
        }
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
    }

    struct PasteboardSnapshot {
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

        var containsMedia: Bool {
            items.contains { contents in
                contents.keys.contains(.png) || contents.keys.contains(.tiff) || contents.keys.contains(.fileURL)
            }
        }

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

    /// Recheck the selection after reading the pasteboard (which can block on lazy owners).
    /// Send only a paste, never an action. The caller must independently verify the landed text.
    @MainActor
    static func pasteLiveSelection(_ text: String, pid: pid_t, verified: () -> Bool) -> Bool {
        let board = NSPasteboard.general
        let snapshot = PromisedPasteCoordinator.claimPendingSnapshot(for: board) ?? PasteboardSnapshot(board)
        let key = keyCodeForV()
        guard verified() else { return false }
        write(text, to: board, transient: snapshot != nil)
        let count = board.changeCount
        guard board.string(forType: .string) == text, verified(), board.changeCount == count else {
            if board.changeCount == count { snapshot?.restore(to: board) }
            return false
        }
        postKey(key, flags: .maskCommand, target: pid)
        if let snapshot {
            PromisedPasteCoordinator.trackEagerRestore(
                pasteboard: board, changeCount: count, snapshot: snapshot, postPasteAction: nil, expectedFocus: nil)
        }
        return true
    }

    /// Text put on the clipboard for one paste, with what was there before kept aside.
    struct LoadedClipboard {
        /// Whether the text is still what a paste would paste. Any thread.
        var isCurrent: () -> Bool
        /// The paste was sent: the earlier clipboard comes back once the app has read this one.
        var finish: () -> Void
        /// Nothing was sent: the earlier clipboard comes back now.
        var putBack: () -> Void
    }

    /// Nil when the clipboard did not take the text: a paste would paste something else. When another
    /// app has written to it since, the answer is one that is not current.
    @MainActor
    static func loadClipboard(_ text: String, board: NSPasteboard = .general) -> LoadedClipboard? {
        let snapshot = PromisedPasteCoordinator.claimPendingSnapshot(for: board) ?? PasteboardSnapshot(board)
        write(text, to: board, transient: snapshot != nil)
        let count = board.changeCount
        let loaded = LoadedClipboard(
            isCurrent: { board.changeCount == count },
            finish: {
                guard let snapshot else { return }
                PromisedPasteCoordinator.trackEagerRestore(
                    pasteboard: board, changeCount: count, snapshot: snapshot, postPasteAction: nil, expectedFocus: nil)
            },
            putBack: { if board.changeCount == count { snapshot?.restore(to: board) } })
        if board.string(forType: .string) != text, loaded.isCurrent() {
            loaded.putBack()
            return nil
        }
        return loaded
    }

    static func pressCommand(_ keyCode: CGKeyCode, in pid: pid_t) {
        postKey(keyCode, flags: .maskCommand, target: pid)
    }

    private static func postKey(_ keyCode: CGKeyCode, flags: CGEventFlags, target: pid_t? = nil) {
        let source = CGEventSource(stateID: .hidSystemState)
        for keyDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: keyDown) else {
                continue
            }
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: HotkeyMonitor.syntheticEventTag)
            if let target { event.postToPid(target) }
            else { event.post(tap: .cghidEventTap) }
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
