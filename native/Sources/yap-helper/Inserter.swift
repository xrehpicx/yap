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
        // Settle any prior pending promised-paste transaction before snapshotting the clipboard.
        PromisedPasteCoordinator.flushPending()
        let pasteboard = NSPasteboard.general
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
        let pbSnapshot: PasteboardSnapshot? = needsSnapshot ? PasteboardSnapshot(pasteboard) : nil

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
        if prepared.pasteboardSnapshot != nil {
            let owner = PromisedPasteOwner(text: pasted)
            owner.publish(to: pasteboard)
            prepared.armedOwner = owner
        } else {
            prepared.armedOwner = nil
            write(pasted, to: pasteboard, transient: false)
        }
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
    static func deliver(
        _ text: String, config: Config, pressReturn: Bool = false,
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

        let canSend = pressReturn && (effectiveTarget.map(matchesFocusSnapshot) ?? true)
        if pressReturn && !canSend {
            Log.info("auto-send suppressed: focus moved before paste")
        }

        let pasted = config.trailingSpace && !canSend ? text + " " : text

        // Ambiguous focus (e.g. non-text browser/Electron/desktop window vs terminal):
        // Probe with a promised pasteboard + Cmd+V so we know for certain whether the frontmost
        // app actually consumed the paste instead of silently dropping it.
        if focus == .unknown {
            PromisedPasteCoordinator.flushPending()
            let snapshot: PasteboardSnapshot?
            if let prepared,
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

            let expectedFocus = canSend ? (effectiveTarget ?? captureFocusSnapshot()) : nil
            PromisedPasteCoordinator.trackUnknownProbe(
                owner: owner,
                pasteboard: pasteboard,
                changeCount: changeCount,
                snapshot: snapshot,
                rawText: text,
                restoreOnPaste: config.restoreClipboard,
                autoCopyWhenNoField: config.autoCopyWhenNoField,
                sendReturn: canSend,
                expectedFocus: expectedFocus,
                onOutcome: onUnknownOutcome)
            return (.probing, canSend)
        }

        let restore = focus == .text && config.restoreClipboard

        // Fast path 1: Pre-Armed clipboard already contains the exact payload (~0.064 ms total!).
        let snapshot: PasteboardSnapshot?
        let changeCount: Int
        let promisedOwner: PromisedPasteOwner?
        if sameApp, let prepared,
            prepared.armedText == pasted,
            let armedCount = prepared.armedChangeCount,
            !(prepared.armedOwner?.ownershipLost ?? false),
            pasteboard.changeCount == armedCount,
            (restore && prepared.pasteboardSnapshot != nil) || prepared.armedOwner == nil
        {
            snapshot = restore ? prepared.pasteboardSnapshot : nil
            changeCount = armedCount
            promisedOwner = prepared.armedOwner
            prepared.armedText = nil
            prepared.armedChangeCount = nil
            prepared.armedOwner = nil
        } else {
            // Settle any prior pending promised paste before taking a fresh snapshot.
            PromisedPasteCoordinator.flushPending()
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
            prepared?.armedOwner = nil
            if snapshot != nil {
                let owner = PromisedPasteOwner(text: pasted)
                owner.publish(to: pasteboard)
                promisedOwner = owner
            } else {
                promisedOwner = nil
                write(pasted, to: pasteboard, transient: false)
            }
            changeCount = pasteboard.changeCount
        }

        // Mark injection time so only receipts AFTER Cmd+V trigger settle/auto-submit.
        promisedOwner?.markInjected()
        postKey(keyCodeForV(), flags: .maskCommand)

        let expectedFocus = canSend ? (effectiveTarget ?? captureFocusSnapshot()) : nil
        if let snapshot, let promisedOwner {
            // Event-driven restore + receipt-aware auto-send via promised pasteboard.
            // Adapted from Handy (https://github.com/cjpais/Handy, src-tauri/src/paste_tx/macos.rs, MIT).
            PromisedPasteCoordinator.track(
                owner: promisedOwner,
                pasteboard: pasteboard,
                changeCount: changeCount,
                snapshot: snapshot,
                sendReturn: canSend,
                expectedFocus: expectedFocus)
            return (.pasted, canSend)
        }

        if canSend {
            // Non-restoring paste: give target app time to insert before Return.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                if let expectedFocus, !matchesFocusSnapshot(expectedFocus) {
                    Log.info("auto-send suppressed: focus moved before Return")
                    return
                }
                postKey(CGKeyCode(kVK_Return), flags: [])
            }
        }

        if let snapshot {
            // Fallback fixed timer when not using promised pasteboard.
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
            let owner: PromisedPasteOwner
            let pasteboard: NSPasteboard
            let changeCount: Int
            let mode: Mode
            let sendReturn: Bool
            let expectedFocus: FocusSnapshot?
            var settled = false
            var returnSent = false
            var settleWork: DispatchWorkItem?
            var deadlineWork: DispatchWorkItem?
            var returnWork: DispatchWorkItem?

            init(
                owner: PromisedPasteOwner, pasteboard: NSPasteboard, changeCount: Int,
                mode: Mode, sendReturn: Bool, expectedFocus: FocusSnapshot?
            ) {
                self.owner = owner
                self.pasteboard = pasteboard
                self.changeCount = changeCount
                self.mode = mode
                self.sendReturn = sendReturn
                self.expectedFocus = expectedFocus
            }
        }

        private static var current: Pending?

        static func flushPending() {
            guard let pending = current else { return }
            settle(pending)
        }

        static func track(
            owner: PromisedPasteOwner, pasteboard: NSPasteboard, changeCount: Int,
            snapshot: PasteboardSnapshot, sendReturn: Bool, expectedFocus: FocusSnapshot?
        ) {
            flushPending()
            let pending = Pending(
                owner: owner, pasteboard: pasteboard, changeCount: changeCount,
                mode: .restoreAfterPaste(snapshot: snapshot),
                sendReturn: sendReturn, expectedFocus: expectedFocus)
            current = pending

            owner.onTextReceipt = { [weak pending] in
                guard let pending, !pending.settled else { return }
                // Target app read the pasted string: schedule Return (if enabled) and quick restore.
                if pending.sendReturn && !pending.returnSent {
                    pending.returnWork?.cancel()
                    let rw = DispatchWorkItem { [weak pending] in
                        guard let pending, !pending.returnSent else { return }
                        pending.returnSent = true
                        if let expected = pending.expectedFocus, !Inserter.matchesFocusSnapshot(expected) {
                            Log.info("auto-send suppressed: focus moved before Return")
                            return
                        }
                        Inserter.postKey(CGKeyCode(kVK_Return), flags: [])
                    }
                    pending.returnWork = rw
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: rw)
                }
                pending.settleWork?.cancel()
                let sw = DispatchWorkItem { [weak pending] in
                    guard let pending else { return }
                    settle(pending)
                }
                pending.settleWork = sw
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: sw)
            }

            // Fallback Return timer if target app does not trigger a lazy receipt cleanly.
            if sendReturn {
                let rw = DispatchWorkItem { [weak pending] in
                    guard let pending, !pending.returnSent else { return }
                    pending.returnSent = true
                    if let expected = pending.expectedFocus, !Inserter.matchesFocusSnapshot(expected) {
                        Log.info("auto-send suppressed: focus moved before Return")
                        return
                    }
                    Inserter.postKey(CGKeyCode(kVK_Return), flags: [])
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
            sendReturn: Bool,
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
                sendReturn: sendReturn,
                expectedFocus: expectedFocus
            )
            current = pending

            owner.onTextReceipt = { [weak pending] in
                guard let pending, !pending.settled else { return }
                if pending.sendReturn && !pending.returnSent {
                    pending.returnWork?.cancel()
                    let rw = DispatchWorkItem { [weak pending] in
                        guard let pending, !pending.returnSent else { return }
                        pending.returnSent = true
                        if let expected = pending.expectedFocus, !Inserter.matchesFocusSnapshot(expected) {
                            Log.info("auto-send suppressed: focus moved before Return")
                            return
                        }
                        Inserter.postKey(CGKeyCode(kVK_Return), flags: [])
                    }
                    pending.returnWork = rw
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: rw)
                }
                pending.settleWork?.cancel()
                let sw = DispatchWorkItem { [weak pending] in
                    guard let pending else { return }
                    settle(pending)
                }
                pending.settleWork = sw
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: sw)
            }

            // If no app reads the promised pasteboard within 180 ms, no text input accepted Cmd+V.
            let dw = DispatchWorkItem { [weak pending] in
                guard let pending else { return }
                settle(pending)
            }
            pending.deadlineWork = dw
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: dw)
        }

        private static func settle(_ pending: Pending) {
            guard !pending.settled else { return }
            pending.settled = true
            pending.settleWork?.cancel()
            pending.deadlineWork?.cancel()
            pending.owner.onTextReceipt = nil
            if current === pending { current = nil }

            let stillOurs = !pending.owner.ownershipLost && pending.pasteboard.changeCount == pending.changeCount
            switch pending.mode {
            case .restoreAfterPaste(let snapshot):
                if stillOurs {
                    snapshot.restore(to: pending.pasteboard)
                }
            case .unknownProbe(let snapshot, let rawText, let restoreOnPaste, let autoCopyWhenNoField, let onOutcome):
                if pending.owner.receiptAfterInjection {
                    if restoreOnPaste, stillOurs, let snapshot {
                        snapshot.restore(to: pending.pasteboard)
                    } else if !restoreOnPaste, stillOurs {
                        // Rewrite cleanly without transient markers so clipboard managers keep it if desired.
                        Inserter.write(pending.owner.text, to: pending.pasteboard, transient: false)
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

    private static func write(_ text: String, to pasteboard: NSPasteboard, transient: Bool) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        if transient {
            // nspasteboard.org marker: clipboard managers skip entries that are about to be replaced.
            for type in concealmentTypes {
                pasteboard.setData(Data(), forType: type)
            }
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
