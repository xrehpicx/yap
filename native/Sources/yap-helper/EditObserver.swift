import AppKit
import ApplicationServices
import Foundation

/// The text of the watched field at one moment. `text == ""` is a successful read of an empty field.
struct EditFieldSnapshot: Equatable, Sendable {
    var text: String
    /// Caret position as a character offset into `EditDiff.normalizeForMatching(text)`, when known.
    var caret: Int?
}

enum EditFieldEvent: Sendable {
    case valueChanged
    case focusChanged
    case destroyed
}

/// Reads and observes the single field that received Yap's paste. The production implementation uses
/// Accessibility; tests inject a scripted one, so the observer's logic runs without any permission.
protocol EditFieldSession: AnyObject {
    /// True for password fields, which are never read or observed.
    var isSecure: Bool { get }
    /// nil when the read failed; an empty string when the field is empty.
    func read() -> EditFieldSnapshot?
    /// Whether the app that received the paste is still frontmost.
    func isTargetFrontmost() -> Bool
    /// Starts change notifications; returns false when only polling is available.
    func startObserving(_ handler: @escaping @Sendable (EditFieldEvent) -> Void) -> Bool
    /// Switches to the app's currently focused element when the original one did not hold the paste.
    func retarget()
    func stop()
}

extension EditFieldSession {
    func retarget() {}
}

/// Everything the observer needs about one paste.
struct EditWatchRequest {
    var pastedText: String
    /// The text before local AI polish rewrote it; corrections of words only polish introduced are skipped.
    var rawBeforePolish: String?
    var applied: [AppliedLearnedRule] = []
    var watched: [ObservedLearnedWord] = []
    var pid: pid_t
    var bundleID: String
    var element: AXUIElement?
    /// Asked before every read and again before anything is reported. Once it is false the watch is
    /// dropped with what it had seen. It has to stay false after a lock has come and gone.
    var mayLearn: @Sendable () -> Bool = { true }
    /// What was dictated and what became of it, when the two differ. Called on the observer's own
    /// queue. Never for a secure field: those are not read.
    var onCommitted: (@Sendable (_ dictated: String, _ committed: String) -> Void)?
}

struct EditWatchResult {
    var outcome: EditOutcome
    var bundleID: String
    var reason: EditObserver.FinishReason
}

/// Watches the field that received a paste and reports what the user changed. Every Accessibility read,
/// diff and timer runs on the utility `yap.edit-observer` queue, and notifications arrive on a dedicated
/// background run loop, so neither the main thread nor the hotkey → paste path ever waits on it.
///
/// Privacy: only the one field Yap pasted into, never secure fields, for at most `maxWindow` seconds,
/// and only while `mayLearn` says so. Logs carry counts and reasons only, never a word, in debug mode too.
final class EditObserver: @unchecked Sendable {
    enum FinishReason: String, Sendable {
        case settled
        case cleared
        case sent
        case nextTake = "next-take"
        case appSwitch = "app-switch"
        case focusChange = "focus-change"
        case destroyed
        case maxWindow = "max-window"
        case unreadable
    }

    struct Timing {
        /// Times after the paste at which the baseline read is attempted.
        var baselineDelays: [TimeInterval] = [0.25, 0.6, 1.2, 2.0]
        var poll: TimeInterval = 1.0
        var debounce: TimeInterval = 0.06
        /// Finalize once an edit has been left alone this long.
        var settle: TimeInterval = 3.0
        var maxWindow: TimeInterval = 75
    }

    typealias SessionFactory = (EditWatchRequest) -> EditFieldSession?

    private let queue = DispatchQueue(label: "yap.edit-observer", qos: .utility)
    private let timing: Timing
    private let makeSession: SessionFactory
    private let callbackQueue: DispatchQueue

    // Queue-confined state.
    private var generation = 0
    private var request: EditWatchRequest?
    private var session: EditFieldSession?
    private var onResult: ((EditWatchResult) -> Void)?
    private var baseline: EditDiff.Baseline?
    private var lastNonEmptySpan = ""
    private var lastChangeAt = Date.distantPast
    private var startedAt = Date.distantPast
    private var failedReads = 0
    private var pollTimer: DispatchSourceTimer?
    private var trailingRead: DispatchWorkItem?
    private var lastEventReadAt = Date.distantPast

    init(
        timing: Timing = Timing(), callbackQueue: DispatchQueue = .main,
        sessionFactory: @escaping SessionFactory = AXEditFieldSession.make
    ) {
        self.timing = timing
        self.callbackQueue = callbackQueue
        self.makeSession = sessionFactory
    }

    var isWatching: Bool {
        queue.sync { request != nil }
    }

    /// Blocks until queued work has run (tests).
    func waitUntilIdle() {
        queue.sync {}
    }

    /// Starts watching right after Yap pasted. A watch already running is flushed first.
    func beginWatching(_ request: EditWatchRequest, onResult: @escaping (EditWatchResult) -> Void) {
        let cleaned = EditDiff.normalizeForMatching(request.pastedText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        var request = request
        request.pastedText = cleaned
        queue.async { [self] in
            if self.request != nil { flushOnQueue(.nextTake) }
            generation += 1
            let gen = generation
            guard request.mayLearn() else {
                miss("locked")
                return
            }
            self.request = request
            self.onResult = onResult
            startedAt = Date()
            guard let session = makeSession(request) else {
                miss("no-element")
                return
            }
            self.session = session
            // Password fields are never read or observed.
            if session.isSecure {
                miss("secure")
                return
            }
            scheduleBaseline(attempt: 0, generation: gen)
        }
    }

    /// One last read (if the field still holds the paste), then reports what changed. Used when the next take
    /// starts, the app or focus changes, or the watch window ends.
    func flush(reason: FinishReason, unlessPID pid: pid_t? = nil) {
        queue.async { [self] in
            if let pid, request?.pid == pid { return }
            flushOnQueue(reason)
        }
    }

    /// Stops without learning anything (Yap paused, or learning switched off).
    func cancel() {
        queue.async { [self] in reset() }
    }

    // MARK: - Baseline

    private func scheduleBaseline(attempt: Int, generation gen: Int) {
        guard attempt < timing.baselineDelays.count else {
            miss("not-found")
            return
        }
        let due = startedAt.addingTimeInterval(timing.baselineDelays[attempt])
        let delay = max(0, due.timeIntervalSinceNow)
        queue.asyncAfter(deadline: .now() + delay) { [self] in
            guard generation == gen, request != nil, baseline == nil else { return }
            captureBaseline(attempt: attempt, generation: gen)
        }
    }

    private func captureBaseline(attempt: Int, generation gen: Int) {
        guard let request, let session else { return }
        guard request.mayLearn() else {
            miss("locked")
            return
        }
        guard session.isTargetFrontmost() else {
            miss("app-switch")
            return
        }
        if session.isSecure {
            miss("secure")
            return
        }
        guard let snapshot = session.read(),
            let found = EditDiff.baseline(pasted: request.pastedText, in: snapshot.text, caret: snapshot.caret)
        else {
            // Electron editors build their tree late; the element captured at key-down may be a wrapper.
            session.retarget()
            scheduleBaseline(attempt: attempt + 1, generation: gen)
            return
        }
        baseline = found
        lastNonEmptySpan = found.span
        lastChangeAt = Date()
        failedReads = 0
        let tokenCount = EditDiff.tokens(in: found.span).count
        Log.info("edit-learn: watching \(request.bundleID) (\(tokenCount) tokens)")

        let observing = session.startObserving { [weak self] event in
            guard let self else { return }
            self.queue.async { self.handle(event, generation: gen) }
        }
        let poll = DispatchSource.makeTimerSource(queue: queue)
        // Without notifications, poll a little faster.
        let interval = observing ? timing.poll : min(timing.poll, 0.4)
        poll.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(100))
        poll.setEventHandler { [weak self] in
            guard let self, self.generation == gen else { return }
            self.readAndUpdate()
        }
        poll.resume()
        pollTimer = poll
    }

    // MARK: - Events

    private func handle(_ event: EditFieldEvent, generation gen: Int) {
        guard generation == gen, baseline != nil else { return }
        switch event {
        case .destroyed:
            finalize(.destroyed)
        case .focusChanged:
            flushOnQueue(.focusChange)
        case .valueChanged:
            // Leading edge: read now, so an edit followed by a fast send is never missed. Trailing edge: one more
            // read once typing pauses for `debounce`.
            let now = Date()
            if now.timeIntervalSince(lastEventReadAt) >= timing.debounce {
                lastEventReadAt = now
                readAndUpdate()
                guard generation == gen, request != nil else { return }
            }
            trailingRead?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.generation == gen, self.request != nil else { return }
                self.lastEventReadAt = Date()
                self.readAndUpdate()
            }
            trailingRead = work
            queue.asyncAfter(deadline: .now() + timing.debounce, execute: work)
        }
    }

    /// Drops the watch, unreported, when something has locked since it began.
    private func dropIfLocked() -> Bool {
        guard let request, !request.mayLearn() else { return false }
        Log.info("edit-learn: dropped (locked)")
        reset()
        return true
    }

    private func readAndUpdate() {
        guard let baseline, let session, !dropIfLocked() else { return }
        guard session.isTargetFrontmost() else {
            flushOnQueue(.appSwitch)
            return
        }
        guard let snapshot = session.read() else {
            failedReads += 1
            if failedReads >= 3 { finalize(.unreadable) }
            return
        }
        failedReads = 0
        if snapshot.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Successful empty read: the message was sent or the field cleared. Freeze what was last seen.
            finalize(.cleared)
            return
        }
        guard let span = EditDiff.extractEditedSpan(
            pasted: baseline.span, anchors: baseline.anchors, from: snapshot.text, caret: snapshot.caret)
        else {
            if EditDiff.tokenOverlap(lastNonEmptySpan, snapshot.text) < 0.5 { finalize(.sent) }
            return
        }
        // After a send, some composers show placeholder text instead of nothing; never learn from it.
        if !EditDiff.isLikelySameSpan(baseline: baseline.span, candidate: span, applied: request?.applied ?? []) {
            finalize(.sent)
            return
        }
        let now = Date()
        if span != lastNonEmptySpan {
            lastNonEmptySpan = span
            lastChangeAt = now
        } else if lastNonEmptySpan != baseline.span, now.timeIntervalSince(lastChangeAt) >= timing.settle {
            finalize(.settled)
            return
        }
        if now.timeIntervalSince(startedAt) >= timing.maxWindow {
            finalize(.maxWindow)
        }
    }

    private func flushOnQueue(_ reason: FinishReason) {
        guard request != nil, !dropIfLocked() else { return }
        guard let baseline, let session else {
            miss("flushed-before-baseline")
            return
        }
        if let snapshot = session.read(),
            !snapshot.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let span = EditDiff.extractEditedSpan(
                pasted: baseline.span, anchors: baseline.anchors, from: snapshot.text, caret: snapshot.caret),
            EditDiff.isLikelySameSpan(baseline: baseline.span, candidate: span, applied: request?.applied ?? [])
        {
            lastNonEmptySpan = span
        }
        finalize(reason)
    }

    // MARK: - Finishing

    private func finalize(_ reason: FinishReason) {
        guard let request, let baseline else {
            reset()
            return
        }
        // Asked again: the last read may have waited on the other app.
        guard !dropIfLocked() else { return }
        let callback = onResult
        let finalSpan = lastNonEmptySpan
        let elapsed = Date().timeIntervalSince(startedAt)
        reset()
        if finalSpan != baseline.span { request.onCommitted?(baseline.span, finalSpan) }

        var outcome = EditDiff.analyze(
            original: baseline.span, edited: finalSpan, rawBeforePolish: request.rawBeforePolish,
            applied: request.applied, watched: request.watched)
        // Deleting an unedited 1–2 word dictation right after paste ("Yes." → ⌘A Backspace) clears
        // the field; do not treat that rapid clear as positive proof that the user kept the word.
        if reason == .cleared, finalSpan == baseline.span, elapsed < 2.5,
            EditDiff.tokens(in: baseline.span).count <= 2
        {
            outcome.keeps = []
        }
        var line = "edit-learn: finalized reason=\(reason.rawValue) hunks=\(outcome.hunkCount) "
            + "corrections=\(outcome.corrections.count) keeps=\(outcome.keeps.count) reverts=\(outcome.reverts.count)"
        if outcome.skippedPolish > 0 { line += " skipped-polish=\(outcome.skippedPolish)" }
        Log.info(line)
        guard !outcome.isEmpty, let callback else { return }
        let result = EditWatchResult(outcome: outcome, bundleID: request.bundleID, reason: reason)
        callbackQueue.async {
            guard request.mayLearn() else {
                Log.info("edit-learn: dropped (locked)")
                return
            }
            callback(result)
        }
    }

    private func miss(_ reason: String) {
        Log.info("edit-learn: baseline miss (\(reason))")
        reset()
    }

    private func reset() {
        generation += 1
        pollTimer?.cancel()
        pollTimer = nil
        trailingRead?.cancel()
        trailingRead = nil
        session?.stop()
        session = nil
        request = nil
        onResult = nil
        baseline = nil
        lastNonEmptySpan = ""
        failedReads = 0
    }
}

// MARK: - Accessibility implementation

/// Reads the pasted-into element through Accessibility and observes it with an `AXObserver` on a dedicated
/// background run loop.
final class AXEditFieldSession: EditFieldSession, @unchecked Sendable {
    private let pid: pid_t
    private var element: AXUIElement
    private var retargeted = false
    private var observer: AXObserver?
    private var box: AXNotificationBox?

    static func make(_ request: EditWatchRequest) -> EditFieldSession? {
        guard AXIsProcessTrusted() else { return nil }
        // Electron composers (T3 Code, Slack, Notion…) only expose text once asked, even with screen context off.
        ScreenContext.enableElectronAccessibility(pid: request.pid)
        guard let element = request.element ?? focusedElement(pid: request.pid) else { return nil }
        return AXEditFieldSession(pid: request.pid, element: element)
    }

    private init(pid: pid_t, element: AXUIElement) {
        self.pid = pid
        self.element = element
    }

    var isSecure: Bool { Self.isSecure(element) }

    private static func isSecure(_ element: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(element, 0.25)
        for attribute in [kAXSubroleAttribute, kAXRoleAttribute] {
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
                (value as? String) == "AXSecureTextField"
            {
                return true
            }
        }
        return false
    }

    func isTargetFrontmost() -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    func retarget() {
        guard !retargeted, let focused = Self.focusedElement(pid: pid), !CFEqual(focused, element) else { return }
        retargeted = true
        element = focused
    }

    func read() -> EditFieldSnapshot? {
        guard !isSecure else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.25)
        // 1) Native fields and most web text areas. A successful empty value is an empty field: never fall
        //    through to child text, which after a send is usually the composer's placeholder.
        var value: CFTypeRef?
        let valueResult = AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value)
        if valueResult == .success, let text = value as? String, !text.isEmpty {
            return EditFieldSnapshot(text: text, caret: caret(in: text))
        }
        // 2) Chromium / Electron `contenteditable` editors.
        var markerRange: CFTypeRef?
        if AXUIElementCopyParameterizedAttributeValue(
            element, "AXTextMarkerRangeForUIElement" as CFString, element, &markerRange) == .success,
            let markerRange
        {
            var text: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(
                element, "AXStringForTextMarkerRange" as CFString, markerRange, &text) == .success,
                let string = text as? String
            {
                return EditFieldSnapshot(text: string, caret: string.isEmpty ? nil : caret(in: string))
            }
        }
        if valueResult == .success, value is String {
            return EditFieldSnapshot(text: "", caret: nil)
        }
        // 3) Editors exposing paragraphs only as child `AXStaticText` nodes (bounded shallow walk).
        return collectChildText(of: element, maxNodes: 64).map { EditFieldSnapshot(text: $0, caret: nil) }
    }

    private func caret(in raw: String) -> Int? {
        var rangeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeValue) == .success,
            let rangeValue, CFGetTypeID(rangeValue) == AXValueGetTypeID()
        else { return nil }
        var range = CFRange()
        guard AXValueGetValue(rangeValue as! AXValue, .cfRange, &range), range.location >= 0 else { return nil }
        let utf16 = raw.utf16
        guard range.location <= utf16.count,
            let end = utf16.index(utf16.startIndex, offsetBy: range.location, limitedBy: utf16.endIndex),
            let prefix = String(utf16[utf16.startIndex..<end])
        else { return nil }
        return EditDiff.normalizeForMatching(prefix).count
    }

    func startObserving(_ handler: @escaping @Sendable (EditFieldEvent) -> Void) -> Bool {
        var created: AXObserver?
        guard AXObserverCreate(pid, axEditObserverCallback, &created) == .success, let observer = created else {
            return false
        }
        let box = AXNotificationBox(handler: handler)
        let refcon = Unmanaged.passUnretained(box).toOpaque()
        var any = false
        for name in [kAXValueChangedNotification, kAXUIElementDestroyedNotification] {
            if AXObserverAddNotification(observer, element, name as CFString, refcon) == .success { any = true }
        }
        let app = AXUIElementCreateApplication(pid)
        _ = AXObserverAddNotification(observer, app, kAXFocusedUIElementChangedNotification as CFString, refcon)
        guard any else { return false }
        self.observer = observer
        self.box = box
        AXRunLoopThread.shared.add(AXObserverGetRunLoopSource(observer))
        return true
    }

    func stop() {
        guard let observer, let box else { return }
        self.observer = nil
        self.box = nil
        box.disable()
        let element = self.element
        let pid = self.pid
        // Removal happens on the run loop thread, so no callback can be running while the box is released.
        AXRunLoopThread.shared.perform {
            for name in [kAXValueChangedNotification, kAXUIElementDestroyedNotification] {
                AXObserverRemoveNotification(observer, element, name as CFString)
            }
            AXObserverRemoveNotification(
                observer, AXUIElementCreateApplication(pid), kAXFocusedUIElementChangedNotification as CFString)
            AXRunLoopThread.shared.remove(AXObserverGetRunLoopSource(observer))
            withExtendedLifetime(box) {}
        }
    }

    private static func focusedElement(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
            let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return (value as! AXUIElement)
    }

    private func collectChildText(of root: AXUIElement, maxNodes: Int) -> String? {
        var queue = [root]
        var index = 0
        var pieces: [String] = []
        while index < queue.count, index < maxNodes {
            let current = queue[index]
            index += 1
            if index > 1 {
                var roleRef: CFTypeRef?
                AXUIElementCopyAttributeValue(current, kAXRoleAttribute as CFString, &roleRef)
                if (roleRef as? String) == kAXStaticTextRole {
                    var valueRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(current, kAXValueAttribute as CFString, &valueRef) == .success,
                        let text = valueRef as? String, !text.isEmpty
                    {
                        pieces.append(text)
                    }
                    continue
                }
            }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(current, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                let children = childrenRef as? [AXUIElement]
            {
                queue.append(contentsOf: children)
            }
        }
        return pieces.isEmpty ? nil : pieces.joined(separator: "\n")
    }
}

/// Holds the event handler for one `AXObserver`; disabled before it is released.
private final class AXNotificationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (EditFieldEvent) -> Void)?

    init(handler: @escaping @Sendable (EditFieldEvent) -> Void) {
        self.handler = handler
    }

    func disable() {
        lock.lock()
        handler = nil
        lock.unlock()
    }

    func fire(_ notification: String) {
        lock.lock()
        let handler = self.handler
        lock.unlock()
        guard let handler else { return }
        switch notification {
        case kAXValueChangedNotification: handler(.valueChanged)
        case kAXUIElementDestroyedNotification: handler(.destroyed)
        case kAXFocusedUIElementChangedNotification: handler(.focusChanged)
        default: break
        }
    }
}

private let axEditObserverCallback: AXObserverCallback = { _, _, notification, refcon in
    guard let refcon else { return }
    let box = Unmanaged<AXNotificationBox>.fromOpaque(refcon).takeUnretainedValue()
    box.fire(notification as String)
}

/// A background thread whose run loop hosts `AXObserver` sources, keeping notifications off the main thread.
final class AXRunLoopThread: Thread, @unchecked Sendable {
    static let shared: AXRunLoopThread = {
        let thread = AXRunLoopThread()
        thread.name = "yap.edit-observer.runloop"
        thread.qualityOfService = .utility
        thread.start()
        thread.ready.wait()
        return thread
    }()

    private let ready = DispatchSemaphore(value: 0)
    private var runLoop: CFRunLoop?

    override func main() {
        runLoop = CFRunLoopGetCurrent()
        // A port keeps the run loop alive with no observers attached.
        RunLoop.current.add(NSMachPort(), forMode: .default)
        ready.signal()
        while !isCancelled {
            _ = RunLoop.current.run(mode: .default, before: .distantFuture)
        }
    }

    func add(_ source: CFRunLoopSource) {
        perform { [runLoop] in
            if let runLoop { CFRunLoopAddSource(runLoop, source, .defaultMode) }
        }
    }

    func remove(_ source: CFRunLoopSource) {
        if let runLoop { CFRunLoopRemoveSource(runLoop, source, .defaultMode) }
    }

    func perform(_ block: @escaping () -> Void) {
        guard let runLoop else { return }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue, block)
        CFRunLoopWakeUp(runLoop)
    }
}
