import AppKit
import ApplicationServices
import Carbon.HIToolbox
import IOKit.ps

/// Everything the engine asks this Mac, and how it waits, so a test can be the Mac.
struct AmbientTraceEnvironment {
    var now: () -> Date = { Date() }
    var frontmost: () -> PhoneSyncPasteApp?
    /// Up to three questions to the app. Off the main thread.
    var window: (PhoneSyncPasteApp) -> AmbientTraceWindow
    /// What is on screen, without the field being typed into. Off the main thread, and never
    /// called in Strict.
    var visibleText: (PhoneSyncPasteApp) -> [String]
    var isBrowser: (_ bundleID: String) -> Bool
    var ambientMuted: () -> Bool
    /// `MakimaFocus.allowed`, but for secure input, which is asked for by itself.
    var allowed: () -> Bool
    var secureInput: () -> Bool
    /// Seconds since the last key, click or move.
    var idleSeconds: () -> TimeInterval
    /// Whether there is enough battery left, and the Mac is cool enough, to read a window.
    var mayReadText: () -> Bool
    /// Runs the first off the main thread and hands its answer to the second on it.
    var offMain: (_ work: @escaping () -> Any?, _ done: @escaping (Any?) -> Void) -> Void
    /// Once, after so many seconds. The returned closure calls it off.
    var after: (_ seconds: TimeInterval, _ body: @escaping () -> Void) -> () -> Void
    /// Every so many seconds until called off.
    var every: (_ seconds: TimeInterval, _ tolerance: TimeInterval, _ body: @escaping () -> Void) -> () -> Void
    /// Once, when somebody is back at the keyboard or the mouse.
    var onNextInput: (_ body: @escaping () -> Void) -> () -> Void
    /// Tells of a change of window, title or focus in this app, until called off.
    var observe: (_ pid: pid_t, _ changed: @escaping () -> Void) -> () -> Void
}

/// Which app and document is in front, as spans. Nothing is asked for on a schedule: an app coming
/// forward, or its window saying it changed, is all that starts anything. The one timer runs while
/// a span is open and looks only at how long nobody has touched this Mac.
///
/// Main thread only.
final class AmbientTraceEngine {
    struct Identity: Equatable, Sendable {
        var id: String
        var name: String
        var deviceClass: AmbientTraceEvent.DeviceClass
    }

    static let debounce: TimeInterval = 0.25
    /// A window that changes its title all the time, as one with a spinner does, is looked at no
    /// more often than this.
    static let pace: TimeInterval = 1
    static let tick: TimeInterval = 60
    static let tolerance: TimeInterval = 30
    static let idleLimit: TimeInterval = 5 * 60
    static let checkpoint: TimeInterval = 5 * 60
    private static let retries: [TimeInterval] = [1, 3]

    private let environment: AmbientTraceEnvironment
    private let store: AmbientTraceStore
    private let identity: Identity
    private let rules: [AmbientTraceBrowserRule]
    private let calendar: Calendar

    private var config = Config()
    private var running = false
    /// A place that pauses Ambient, or a screen that is off.
    private(set) var pausedByPlace = false
    private var asleep = false
    private var spans: AmbientTraceWorkCoalescer
    /// What is shown as "Activity on · Xcode". Only ever an app's name.
    private(set) var currentApp: String?
    var onChange: (() -> Void)?

    private var observed: (pid: pid_t, stop: () -> Void)?
    private var generation = 0
    private var attempts = 0
    private var stopDebounce: (() -> Void)?
    private var stopRetry: (() -> Void)?
    private var lastLook = Date.distantPast
    private var stopTimer: (() -> Void)?
    private var stopTopic: (() -> Void)?
    private var stopWaiting: (() -> Void)?
    private var stopPause: (() -> Void)?
    private var topicFor: AmbientTraceWorkCoalescer.Focus?
    private var lastCheckpoint = Date.distantPast
    /// Nothing is noted from before this: it was forgotten.
    private var notBefore: Double = 0

    init(
        environment: AmbientTraceEnvironment, store: AmbientTraceStore, identity: Identity,
        rules: [AmbientTraceBrowserRule] = AmbientTraceBrowserRule.tested, calendar: Calendar = .current
    ) {
        self.environment = environment
        self.store = store
        self.identity = identity
        self.rules = rules
        self.calendar = calendar
        spans = AmbientTraceWorkCoalescer(calendar: calendar)
    }

    // MARK: - What the app tells it

    func apply(_ next: Config) {
        config = next
        stopPause?()
        stopPause = nil
        let left = next.tracePausedUntil - environment.now().timeIntervalSince1970
        if next.traceEnabled, left > 0 { stopPause = environment.after(left) { [weak self] in self?.look() } }
        if next.traceEnabled, !running {
            running = true
        } else if !next.traceEnabled, running {
            close(resumable: false)
            running = false
            unobserve()
        }
        look()
    }

    func appActivated() { look() }

    /// The screen was locked, the Mac or its display went to sleep, or another user came forward.
    func suspend() {
        asleep = true
        close(resumable: true)
        unobserve()
    }

    func resume() {
        asleep = false
        look()
    }

    /// Ambient was muted or let listen again, which closes this at once and not at the next app.
    func privacyChanged() { look() }

    func setPausedByPlace(_ paused: Bool) {
        guard paused != pausedByPlace else { return }
        pausedByPlace = paused
        look()
    }

    /// Something was forgotten. If it was what is in front, or the time that is in, that is let go
    /// of without another word being written, and what goes on from here is new.
    func forgetIfForgotten() {
        guard let last = spans.latest, store.isForgotten(id: last.id, start: last.start, end: last.end) else { return }
        spans = AmbientTraceWorkCoalescer(calendar: calendar)
        notBefore = environment.now().timeIntervalSince1970.rounded(.up)
        settled()
        look()
    }

    /// Writes down what there is (quitting).
    func stop() {
        close(resumable: true)
        running = false
        unobserve()
        for cancel in [stopPause, stopDebounce, stopRetry, stopWaiting] { cancel?() }
    }

    var isPaused: Bool {
        config.paused || pausedByPlace || config.tracePausedUntil > environment.now().timeIntervalSince1970
    }

    // MARK: - Looking

    private func state() -> AmbientTraceGate.State {
        AmbientTraceGate.State(
            paused: !running || asleep || isPaused, ambientMuted: environment.ambientMuted(), allowed: environment.allowed(),
            secureInput: environment.secureInput(), excluded: config.ambientExcludedApps + config.traceExcludedApps,
            excludedHosts: config.traceExcludedHosts)
    }

    private func look() {
        generation &+= 1
        attempts = 0
        for cancel in [stopDebounce, stopRetry] { cancel?() }
        (stopDebounce, stopRetry) = (nil, nil)
        guard running else { return }
        lastLook = environment.now()
        read(at: lastLook)
    }

    private func read(at time: Date) {
        stopWaiting?()
        stopWaiting = nil
        guard let app = environment.frontmost() else { return close(resumable: true) }
        let refusal = AmbientTraceGate.refusal(of: app, state: state())
        // Not even listened to: an app that may not be noted is asked nothing at all. While a password
        // is typed into one that may, it is heard when that is over.
        if let refusal, refusal != .secureInput {
            unobserve()
            return close(resumable: refusal.isResumable)
        }
        if observed?.pid != app.pid {
            unobserve()
            observed = (app.pid, environment.observe(app.pid) { [weak self] in self?.windowChanged() })
        }
        if let refusal { return close(resumable: refusal.isResumable) }
        let mine = generation
        environment.offMain({ [environment] in environment.window(app) }) { [weak self] answer in
            guard let self, self.generation == mine, let window = answer as? AmbientTraceWindow else { return }
            self.note(app, window, at: time)
        }
    }

    private func windowChanged() {
        // One look for all that changes until then.
        guard running, stopDebounce == nil else { return }
        let wait = max(Self.debounce, Self.pace - environment.now().timeIntervalSince(lastLook))
        stopDebounce = environment.after(min(wait, Self.pace)) { [weak self] in self?.look() }
    }

    private func note(_ app: PhoneSyncPasteApp, _ window: AmbientTraceWindow, at time: Date) {
        let isBrowser = isBrowser(app)
        // Everything asked once more: it took a moment, and a password could be next.
        let refusal = environment.frontmost()?.pid == app.pid
            ? AmbientTraceGate.refusal(of: app, state: state())
                ?? AmbientTraceGate.refusal(
                    of: window, isBrowser: isBrowser, bundleID: app.bundleID ?? "", state: state(), rules: rules)
            : .unreadable
        if let refusal {
            close(resumable: refusal.isResumable)
            // An app that has only just started may not be able to say yet.
            if refusal == .unreadable, attempts < Self.retries.count {
                let mine = generation
                attempts += 1
                stopRetry = environment.after(Self.retries[attempts - 1]) { [weak self] in
                    guard let self, self.generation == mine else { return }
                    self.read(at: self.environment.now())
                }
            }
            return
        }
        let focus = AmbientTraceGate.focus(
            of: app, window: window, isBrowser: isBrowser, websiteNames: config.traceWebsiteNames, rules: rules)
        write(spans.focus(focus, at: seconds(time)))
        if topicFor?.isSame(as: focus) != true { cancelTopic() }
        settled(app: focus.app)
        readTopicSoon(app, focus: focus, isBrowser: isBrowser)
    }

    private func isBrowser(_ app: PhoneSyncPasteApp) -> Bool {
        guard let id = app.bundleID else { return true }
        return AmbientTraceSanitizer.isBrowser(id) || environment.isBrowser(id)
    }

    private func close(resumable: Bool, at time: Date? = nil) {
        write(spans.close(at: seconds(time ?? environment.now()), resumable: resumable))
        cancelTopic()
        settled()
    }

    private func cancelTopic() {
        stopTopic?()
        stopTopic = nil
        topicFor = nil
    }

    private func settled(app: String? = nil) {
        if spans.isActive, stopTimer == nil {
            lastCheckpoint = environment.now()
            stopTimer = environment.every(Self.tick, Self.tolerance) { [weak self] in self?.tick() }
        } else if !spans.isActive {
            stopTimer?()
            stopTimer = nil
        }
        let shown = spans.isActive ? app ?? currentApp : nil
        if shown != currentApp {
            currentApp = shown
            onChange?()
        }
    }

    /// Asks one thing: how long nobody has touched this Mac.
    private func tick() {
        let now = environment.now()
        let idle = environment.idleSeconds()
        guard idle < Self.idleLimit else {
            generation &+= 1
            close(resumable: true, at: now.addingTimeInterval(-idle))
            stopWaiting = environment.onNextInput { [weak self] in self?.look() }
            return
        }
        guard now.timeIntervalSince(lastCheckpoint) >= Self.checkpoint - Self.tolerance else { return }
        lastCheckpoint = now
        write(spans.checkpoint(at: seconds(now)))
    }

    // MARK: - One topic

    private func readTopicSoon(_ app: PhoneSyncPasteApp, focus: AmbientTraceWorkCoalescer.Focus, isBrowser: Bool) {
        // Of a browser only when it is certain that this is not a private window, which having a
        // site to name says.
        guard config.traceTopics, !isBrowser || focus.host != nil, topicFor == nil,
              spans.current.map({ $0.topic == nil || !$0.focus.isSame(as: focus) }) ?? true
        else { return }
        topicFor = focus
        stopTopic = environment.after(AmbientTraceTopic.after) { [weak self] in
            guard let self, self.config.traceTopics, self.environment.mayReadText(),
                  self.environment.frontmost()?.pid == app.pid, AmbientTraceGate.refusal(of: app, state: self.state()) == nil
            else { return }
            let state = self.state()
            self.environment.offMain({ [environment = self.environment, rules = self.rules] () -> Any? in
                // The gate before and after, both times with what has the focus right then.
                func isOpen() -> Bool {
                    let window = environment.window(app)
                    return AmbientTraceGate.refusal(
                        of: window, isBrowser: isBrowser, bundleID: app.bundleID ?? "", state: state, rules: rules) == nil
                }
                guard isOpen() else { return nil }
                let topic = AmbientTraceTopic.distill(environment.visibleText(app), app: focus.app)
                return isOpen() ? topic : nil
            }) { [weak self] answer in
                guard let self, let topic = answer as? String, self.topicFor?.isSame(as: focus) == true,
                      AmbientTraceGate.refusal(of: app, state: self.state()) == nil
                else { return }
                self.write(self.spans.checkpoint(at: self.seconds(self.environment.now())))
                guard let current = self.spans.current, current.focus.isSame(as: focus) else { return }
                self.write(self.spans.setTopic(topic, of: current.id))
            }
        }
    }

    // MARK: - Writing

    private func seconds(_ date: Date) -> Double { max(notBefore, date.timeIntervalSince1970.rounded(.down)) }

    private func write(_ changed: [AmbientTraceWorkCoalescer.Span]) {
        guard !changed.isEmpty else { return }
        let now = environment.now().timeIntervalSince1970
        // In `session` it only has to outlast the day.
        let days = config.traceRetentionDays == 0 ? 1 : config.traceRetentionDays
        store.write(changed.map { span in
            AmbientTraceEvent(
                id: span.id, kind: .work, start: span.start, end: span.end, rev: now,
                expires: span.start + Double(days) * 86_400, deviceId: identity.id, deviceName: identity.name,
                deviceClass: identity.deviceClass,
                work: .init(
                    appId: span.focus.appId, app: span.focus.app, title: span.focus.title, host: span.focus.host,
                    topic: span.topic, depth: config.traceTopics ? .topic : .metadata, switches: span.switches))
        })
    }

    private func unobserve() {
        observed?.stop()
        observed = nil
    }
}

// MARK: - This Mac

extension AmbientTraceEnvironment {
    static func live(ambientMuted: @escaping () -> Bool) -> AmbientTraceEnvironment {
        let reading = DispatchQueue(label: "yap.trace.window", qos: .utility)
        var browsers: Set<String>?
        return AmbientTraceEnvironment(
            frontmost: {
                NSWorkspace.shared.frontmostApplication.map {
                    PhoneSyncPasteApp(name: $0.localizedName, bundleID: $0.bundleIdentifier, pid: $0.processIdentifier)
                }
            },
            window: { AmbientTraceWindowReader.read(pid: $0.pid) },
            visibleText: { app in
                guard let running = NSRunningApplication(processIdentifier: app.pid) else { return [] }
                return ScreenContext.visibleText(
                    of: running, budget: AmbientTraceTopic.budget, maxCharacters: AmbientTraceTopic.maxCharacters,
                    includeFocusedField: false)
            },
            // Whatever says it opens web pages, also one nobody has heard of.
            isBrowser: { id in
                let known = browsers ?? Set(
                    URL(string: "https://example.com").map(NSWorkspace.shared.urlsForApplications(toOpen:))?
                        .compactMap { Bundle(url: $0)?.bundleIdentifier?.lowercased() } ?? [])
                browsers = known
                return known.contains(id.lowercased())
            },
            ambientMuted: ambientMuted,
            allowed: {
                MakimaFocus.allowed(
                    session: CGSessionCopyCurrentDictionary() as? [String: Any], trusted: AXIsProcessTrusted(), secureInput: false)
            },
            secureInput: { IsSecureEventInputEnabled() },
            idleSeconds: {
                CGEventType(rawValue: ~0).map {
                    CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0)
                } ?? 0
            },
            mayReadText: {
                let heat = ProcessInfo.processInfo.thermalState
                guard heat != .serious, heat != .critical else { return false }
                return MacBattery.level.map { $0 >= AmbientTraceTopic.minimumBattery } ?? true
            },
            offMain: { work, done in
                reading.async {
                    let answer = work()
                    DispatchQueue.main.async { done(answer) }
                }
            },
            after: { seconds, body in
                let item = DispatchWorkItem(block: body)
                // By the clock on the wall, so a pause until tomorrow is over tomorrow.
                DispatchQueue.main.asyncAfter(wallDeadline: .now() + seconds, execute: item)
                return { item.cancel() }
            },
            every: { seconds, tolerance, body in
                let timer = Timer(timeInterval: seconds, repeats: true) { _ in body() }
                timer.tolerance = tolerance
                RunLoop.main.add(timer, forMode: .common)
                return { timer.invalidate() }
            },
            onNextInput: { body in
                var monitor: Any?
                let stop = {
                    if let current = monitor { NSEvent.removeMonitor(current) }
                    monitor = nil
                }
                monitor = NSEvent.addGlobalMonitorForEvents(
                    // Not the keys: which modifier is held is all that is ever heard of typing.
                    matching: [.mouseMoved, .leftMouseDown, .scrollWheel, .flagsChanged]
                ) { _ in
                    guard monitor != nil else { return }
                    stop()
                    body()
                }
                return stop
            },
            observe: { pid, changed in
                let observer = AmbientTraceObserver(pid: pid, changed: changed)
                return { observer?.stop() }
            })
    }
}

enum AmbientTraceWindowReader {
    static let timeout: Float = 0.05

    static func read(pid: pid_t) -> AmbientTraceWindow {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        var result = AmbientTraceWindow()
        let parts = ScreenContext.answers(
            app, [kAXFocusedWindowAttribute, kAXMainWindowAttribute, kAXFocusedUIElementAttribute])
        func element(_ answer: ScreenContext.SelectionReader.Answer) -> AXUIElement? {
            guard let value = answer.value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }
        result.isAnswered = ScreenContext.isAnswered(parts[2])
        if let window = element(parts[0]) ?? element(parts[1]) {
            AXUIElementSetMessagingTimeout(window, timeout)
            let words = ScreenContext.answers(window, [kAXTitleAttribute, kAXDocumentAttribute])
            result.title = words[0].value as? String
            result.document = words[1].value as? String
        }
        if let focused = element(parts[2]) {
            AXUIElementSetMessagingTimeout(focused, timeout)
            let words = ScreenContext.answers(focused, [
                kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                kAXPlaceholderValueAttribute, "AXProtectedContent",
            ])
            // What it is has to be known. A label it does not have is no reason to stop.
            if !ScreenContext.isAnswered(words[0]) || !ScreenContext.isAnswered(words[1]) { result.isAnswered = false }
            result.focus = AmbientTraceWindow.Focus(
                role: words[0].value as? String, subrole: words[1].value as? String,
                labels: words[2...4].map { $0.value as? String }, protected: words[5].value as? Bool == true)
        }
        return result
    }
}

/// One app, told of by its own accessibility notifications.
private final class AmbientTraceObserver {
    private let observer: AXObserver
    private let changed: () -> Void
    private var isStopped = false

    init?(pid: pid_t, changed: @escaping () -> Void) {
        var made: AXObserver?
        let callback: AXObserverCallback = { _, _, _, context in
            guard let context else { return }
            Unmanaged<AmbientTraceObserver>.fromOpaque(context).takeUnretainedValue().changed()
        }
        guard AXObserverCreate(pid, callback, &made) == .success, let made else { return nil }
        observer = made
        self.changed = changed
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, AmbientTraceWindowReader.timeout)
        for name in [
            kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification, kAXTitleChangedNotification,
            kAXFocusedUIElementChangedNotification,
        ] {
            AXObserverAddNotification(made, app, name as CFString, Unmanaged.passUnretained(self).toOpaque())
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(made), .defaultMode)
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    }

    deinit { stop() }
}

/// The battery built into this Mac, if there is one.
enum MacBattery {
    /// 0 to 1. Nil on a Mac without one.
    static var level: Double? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
        else { return nil }
        for source in sources {
            guard let about = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  about[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let now = about[kIOPSCurrentCapacityKey] as? Int, let full = about[kIOPSMaxCapacityKey] as? Int, full > 0
            else { continue }
            return Double(now) / Double(full)
        }
        return nil
    }
}
