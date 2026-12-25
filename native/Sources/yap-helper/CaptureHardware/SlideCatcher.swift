import CoreGraphics
import Foundation

/// The window somebody chose to catch slides from.
struct SlideWindow: Equatable, Sendable {
    /// Of the app it belongs to. Nil when macOS would not say, and then it is refused.
    var bundleID: String?
}

/// One window being watched. `start` and `stop` on the main thread.
protocol SlideStream: AnyObject {
    /// `onEnd` is called on the main thread when it ends by itself, or never began.
    func start(onEnd: @escaping () -> Void)
    /// Ends the capture itself. No frame is handed out afterwards.
    func stop()
    /// What the window shows now, in memory only. Nil while it shows nothing. Any thread.
    func frame() -> CGImage?
}

/// Where windows to watch come from. Main thread.
protocol SlideSource: AnyObject {
    /// Lets the user choose one window, or nil when they chose none. `open` starts nothing yet.
    func choose(leavingOut bundleIDs: [String], then: @escaping ((window: SlideWindow, open: () -> SlideStream)?) -> Void)
    /// Takes the chooser away.
    func close()
}

/// What catching slides asks of the rest of Yap. Closed until the app has said otherwise.
struct SlideEnvironment {
    /// Nil while anything is locked.
    var pass: @Sendable () -> MacPrivacyPass? = { nil }
    var meeting: @Sendable () -> MeetingCaptureSignal.Live? = { nil }
    var seconds: @Sendable () -> Double? = { nil }
    var excludedApps: @Sendable () -> [String] = { [] }
    var isScreenAsleep: @Sendable () -> Bool = { true }
    var read: @Sendable (CGImage) throws -> String = { _ in throw CancellationError() }
    var root: URL = AmbientLocalAttachmentStore.rootDirectory
    var notify: (_ title: String, _ detail: String?) -> Void = { _, _ in }
}

/// Slide Catcher: watches one window of the user's choosing while a meeting is recorded, looks at
/// it once a second, and keeps a picture each time it shows a new slide.
///
/// A frame is looked at in memory and forgotten. Only one that is a new slide is ever written, to
/// the attachment store, and never anywhere on the way there. The capture itself is ended, and not
/// just left unread, as soon as the meeting is paused or stopped, anything is locked or forgotten,
/// the screen sleeps, or the window's app is one Yap leaves out. It does not come back by itself.
///
/// Main thread, but for `Run`.
final class SlideCatcher: ObservableObject {
    static let shared = SlideCatcher()

    enum Phase: Equatable { case off, choosing, catching }

    enum End: Equatable {
        case asked, notChosen, paused, meetingOver, locked, excludedApp, screenAsleep, windowGone

        /// What the user is told, for an end they did not ask for. Never which app or window.
        var message: (title: String, detail: String?)? {
            switch self {
            case .asked, .notChosen, .meetingOver: return nil
            case .paused: return ("Slides stopped", "The meeting is paused")
            case .locked: return ("Slides stopped", "Something was locked or forgotten")
            case .excludedApp: return ("Yap leaves that app out", "Choose another window for slides")
            case .screenAsleep: return ("Slides stopped", "The screen went to sleep")
            case .windowGone: return ("Slides stopped", "The window is no longer there")
            }
        }
    }

    @Published private(set) var phase = Phase.off
    private(set) var lastEnd: End?
    var environment = SlideEnvironment()
    /// Nil where macOS does not say which app a chosen window is of: Yap then watches none.
    var source: SlideSource?
    /// Off in a test, which looks when it wants to (`lookNow`).
    var looksByItself = true

    private var run: Run?
    private var timer: Timer?
    /// Goes up with each start and end, so that a choice made for an earlier one is not used.
    private var generation = 0

    var isAvailable: Bool { source != nil }

    /// What one capture is allowed, and what it has seen. Any thread.
    private final class Run: @unchecked Sendable {
        let pass: MacPrivacyPass
        let meeting: MeetingCaptureSignal.Live
        let window: SlideWindow
        let stream: SlideStream
        let environment: SlideEnvironment
        let queue = DispatchQueue(label: "com.yap-dictate.slides", qos: .utility)
        /// On `queue`.
        private var detector = SlideDetector()
        private let lock = NSLock()
        private var isOver = false
        private var isLooking = false

        init(
            pass: MacPrivacyPass, meeting: MeetingCaptureSignal.Live, window: SlideWindow, stream: SlideStream,
            environment: SlideEnvironment
        ) {
            self.pass = pass
            self.meeting = meeting
            self.window = window
            self.stream = stream
            self.environment = environment
        }

        func finish() { lock.withLock { isOver = true } }

        /// Why it has to end now, or nil. Asked before every frame and around every write.
        var reasonToEnd: End? {
            if lock.withLock({ isOver }) { return .asked }
            guard pass.isValid else { return .locked }
            guard let live = environment.meeting(), live.id == meeting.id else { return .meetingOver }
            guard !live.isPaused else { return .paused }
            guard !SlideCatcher.isLeftOut(window, excluded: environment.excludedApps()) else { return .excludedApp }
            return environment.isScreenAsleep() ? .screenAsleep : nil
        }

        /// One look on `queue`, unless the last is still going on.
        func look(then: @escaping () -> Void) {
            let isFree = lock.withLock {
                defer { isLooking = true }
                return !isLooking
            }
            guard isFree else { return }
            queue.async { [self] in
                let kept = autoreleasepool { lookOnce() }
                lock.withLock { isLooking = false }
                if kept { DispatchQueue.main.async(execute: then) }
            }
        }

        /// Whether a new slide was kept.
        func lookOnce() -> Bool {
            guard reasonToEnd == nil, let seconds = environment.seconds(), let image = stream.frame(),
                  let look = SlideHash(image), detector.isWorthReading(look),
                  let text = try? environment.read(image), reasonToEnd == nil,
                  detector.isNew(look, text: text), let picture = MediaImages.encode(image, as: "jpg")
            else { return false }
            do {
                _ = try AmbientLocalAttachmentStore.keepSlide(
                    picture.data, fileExtension: picture.ext, text: text, meeting: meeting, seconds: seconds,
                    root: environment.root, allowed: { reasonToEnd == nil })
                return true
            } catch AmbientLocalAttachmentError.withheld {
                return false
            } catch {
                Log.info("slides: could not keep one")
                return false
            }
        }
    }

    /// Password managers always, Yap's own windows, whatever the user leaves out, and any window
    /// macOS names no app for.
    static func isLeftOut(_ window: SlideWindow, excluded: [String]) -> Bool {
        guard let app = window.bundleID, !app.isEmpty else { return true }
        return MakimaControlPrivacy.isExcludedApp(bundleID: app, extraExcluded: excluded + CallAudioGuard.ownBundleIDs)
    }

    // MARK: Main thread

    func toggle() {
        if phase == .off { start() } else { stop(.asked) }
    }

    func start() {
        guard phase == .off, let source else { return }
        guard let pass = environment.pass() else {
            environment.notify("Slides are off", "Something is locked")
            return
        }
        guard let meeting = environment.meeting(), !meeting.isPaused else { return }
        generation += 1
        let generation = generation
        phase = .choosing
        let leftOut = environment.excludedApps() + MakimaControlPrivacy.excludedPasswordManagerBundleIDs + CallAudioGuard.ownBundleIDs
        source.choose(leavingOut: leftOut) { [weak self] choice in
            self?.chose(choice, generation: generation, pass: pass, meeting: meeting)
        }
    }

    private func chose(
        _ choice: (window: SlideWindow, open: () -> SlideStream)?, generation: Int, pass: MacPrivacyPass,
        meeting: MeetingCaptureSignal.Live
    ) {
        guard self.generation == generation, phase == .choosing else { return }
        guard let choice else { return stop(.notChosen) }
        // Before there is a stream at all.
        guard !Self.isLeftOut(choice.window, excluded: environment.excludedApps()) else { return stop(.excludedApp) }
        guard pass.isValid else { return stop(.locked) }
        let run = Run(
            pass: pass, meeting: meeting, window: choice.window, stream: choice.open(), environment: environment)
        self.run = run
        if let reason = run.reasonToEnd { return stop(reason) }
        phase = .catching
        run.stream.start { [weak self, weak run] in
            guard let self, let run, self.run === run else { return }
            self.stop(.windowGone)
        }
        guard looksByItself else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.lookIfAllowed() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Ends the capture when something changed that it must not go on under.
    func conditionsChanged() {
        guard phase != .off else { return }
        if let run {
            if let reason = run.reasonToEnd { stop(reason) }
        } else if environment.pass() == nil {
            stop(.locked)
        } else if environment.meeting().map(\.isPaused) ?? true {
            stop(.meetingOver)
        }
    }

    private func lookIfAllowed() {
        guard let run else { return }
        if let reason = run.reasonToEnd { return stop(reason) }
        run.look { Self.tellOfASlide() }
    }

    private static func tellOfASlide() { NotificationCenter.default.post(name: .yapSlidesChanged, object: nil) }

    /// One look, waited for. For tests. False too when it ended instead.
    func lookNow() -> Bool {
        guard let run else { return false }
        if let reason = run.reasonToEnd {
            stop(reason)
            return false
        }
        return run.queue.sync { run.lookOnce() }
    }

    func stop(_ reason: End) {
        guard phase != .off else { return }
        generation += 1
        run?.finish()
        run?.stream.stop()
        run = nil
        timer?.invalidate()
        timer = nil
        source?.close()
        phase = .off
        lastEnd = reason
        if let message = reason.message { environment.notify(message.title, message.detail) }
    }
}
