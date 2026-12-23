import AppKit
import SwiftUI

/// The pill near the bottom of the screen that shows what Yap is doing. It follows the system
/// appearance: ink on paper in light mode, paper on ink in dark mode, with Yap's orange caret.
final class HUD {
    enum Content: Equatable {
        /// Recording. Hands-free recording shows a stop button and, when no meeting is active,
        /// a button to seamlessly continue the take as a meeting note.
        case listening(handsFree: Bool, canSwitchToMeeting: Bool = false)
        case transcribing
        /// Reading text aloud via local TTS. Shows live output waveform + pause/play (or replay when
        /// finished), speed, and stop/dismiss controls.
        case speaking(paused: Bool = false, rate: Float = 1.0, finished: Bool = false)
        /// No text input was focused and auto-copy is off; lets the user copy with one click. With a
        /// pass it goes at the first lock or Forget, and a click after that copies nothing.
        case copyPrompt(text: String, pass: MacPrivacyPass? = nil)
        /// Live dictation was held on focus loss and released — tail is parked waiting for return.
        case parked(
            originAppName: String,
            originBundleID: String?,
            bufferedWords: Int,
            fullText: String,
            showCopyAllButton: Bool
        )
        /// Parked tail or live take just landed cleanly — one soft pulse, then hides after 0.6 s.
        case landed
        case message(symbol: String, title: String, detail: String? = nil)

        /// Whether this belongs beside the text it is about. Everything else keeps to the bottom.
        var followsCaret: Bool {
            switch self {
            case .listening, .transcribing, .landed: return true
            case .speaking, .copyPrompt, .parked, .message: return false
            }
        }
    }

    /// Where the pill is: at the bottom of the display in use, or beside the text caret.
    private enum Anchor: Equatable {
        case bottom
        /// The caret is being looked for. What is shown meanwhile waits for the answer, so the pill
        /// never appears in one place and jumps to another.
        case finding(token: UInt64)
        case caret(CaretPlacement)
    }

    enum LiveTypingHUDState: Equatable, Sendable {
        case listening
        case live
        case held(bufferedWords: Int, originAppName: String, originBundleID: String?)
        case draining(bufferedWords: Int, originAppName: String, originBundleID: String?)
    }

    /// Supplies the live input level (0...1) while recording.
    var levelProvider: (() -> Float)? {
        get { model.levelProvider }
        set { model.levelProvider = newValue }
    }

    /// Supplies the rolling 9-bar live audio envelope (oldest at index 0, newest at index 8).
    var waveformProvider: (() -> [Float])? {
        get { model.waveformProvider }
        set { model.waveformProvider = newValue }
    }

    /// Called when the stop button is clicked.
    var onStop: (() -> Void)? {
        get { model.onStop }
        set { model.onStop = newValue }
    }

    /// Called when the pause/play button is clicked on the narration pill.
    var onToggleSpeakerPause: (() -> Void)? {
        get { model.onToggleSpeakerPause }
        set { model.onToggleSpeakerPause = newValue }
    }

    /// Called when the speed button is clicked on the narration pill.
    var onCycleSpeakerRate: (() -> Void)? {
        get { model.onCycleSpeakerRate }
        set { model.onCycleSpeakerRate = newValue }
    }

    /// Called when the replay button is clicked after narration finishes.
    var onReplaySpeaker: (() -> Void)? {
        get { model.onReplaySpeaker }
        set { model.onReplaySpeaker = newValue }
    }

    /// Called when the speaker icon is clicked while background music is active to mute/unmute music.
    var onToggleSpeakerMusicMute: (() -> Void)? {
        get { model.onToggleSpeakerMusicMute }
        set { model.onToggleSpeakerMusicMute = newValue }
    }

    /// Updates the live background music animation & mute indicator on the Read Aloud pill.
    func updateSpeakerMusicState(_ state: Speaker.MusicState) {
        guard model.speakerMusicState != state else { return }
        model.speakerMusicState = state
    }

    /// Supplies the current system resource-pressure state so the HUD can explain *why* an
    /// already-slow transcription (`>= 1.0 s`) or Read Aloud startup (`>= 1.2 s`) is taking longer.
    var resourcePressureStateProvider: (() -> ResourcePressureState)?

    /// Returns true once Read Aloud has delivered its first audio frame so the startup slow-warning
    /// clears immediately (and never re-arms on pause/resume or speed clicks).
    var speakerHasStartedAudioProvider: (() -> Bool)?

    /// Immediately clears any pending Read Aloud startup slow-warning the moment voice begins playing.
    func notifyReadAloudAudioStarted() {
        if case .readAloudStartup = activeLatencyPhase {
            clearLatencyWarning()
        }
    }

    /// Re-evaluates the latency-gated slow-processing warning against the active phase's elapsed wait.
    func refreshResourcePressure(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let phase = activeLatencyPhase else {
            if model.resourcePressureReason != nil {
                model.resourcePressureReason = nil
            }
            return
        }

        let context: HUDLatencyWarningContext
        switch phase {
        case .transcribing(let startedAt):
            context = .transcribing(elapsedSeconds: max(0, now - startedAt))
        case .readAloudStartup(let startedAt):
            let startedAudio = speakerHasStartedAudioProvider?() ?? false
            if startedAudio {
                clearLatencyWarning()
                return
            }
            context = .readAloudStartup(elapsedSeconds: max(0, now - startedAt), hasStartedAudio: false)
        }

        let pressure = resourcePressureStateProvider?() ?? .normal
        let next = SystemResourcePressureMonitor.latencyGatedWarningReason(
            context: context,
            pressure: pressure
        )
        if model.resourcePressureReason != next {
            model.resourcePressureReason = next
        }
    }

    /// Called when the "Meeting" button is clicked on a hands-free take to continue it as a meeting note.
    var onSwitchToMeeting: (() -> Void)? {
        get { model.onSwitchToMeeting }
        set { model.onSwitchToMeeting = newValue }
    }

    /// Called when the user clicks "Copy" on a no-text-field copy prompt pill.
    var onCopyPromptText: ((String, MacPrivacyPass?) -> Void)? {
        get { model.onCopyPromptText }
        set { model.onCopyPromptText = newValue }
    }

    /// Called when the user dismisses a no-text-field copy prompt pill.
    var onDismissCopyPrompt: (() -> Void)? {
        get { model.onDismissCopyPrompt }
        set { model.onDismissCopyPrompt = newValue }
    }

    /// Called when the user clicks the Parked pill to return to the origin app.
    var onActivateParkedOrigin: (() -> Void)? {
        get { model.onActivateParkedOrigin }
        set { model.onActivateParkedOrigin = newValue }
    }

    /// Called when the user clicks "Copy all" on the Parked pill.
    var onCopyParkedAll: (() -> Void)? {
        get { model.onCopyParkedAll }
        set { model.onCopyParkedAll = newValue }
    }

    /// Called when the user dismisses the Parked pill.
    var onDismissParked: (() -> Void)? {
        get { model.onDismissParked }
        set { model.onDismissParked = newValue }
    }

    /// Updates the live-typing caret & ink-bead state displayed on the recording pill.
    func updateLiveTypingState(_ state: LiveTypingHUDState) {
        guard model.liveTypingState != state else { return }
        model.liveTypingState = state
    }

    /// Triggers a tiny 1.5 pt horizontal caret micro-nudge when a word lands in `.live` mode.
    func pulseLiveTypedWord() {
        model.liveWordNudgeToken &+= 1
    }

    /// Shows the interactive Parked pill (hollow static caret + origin app icon + beads + Copy).
    func showParked(
        originAppName: String,
        originBundleID: String?,
        bufferedWords: Int,
        fullText: String,
        showCopyAllButton: Bool
    ) {
        show(.parked(
            originAppName: originAppName,
            originBundleID: originBundleID,
            bufferedWords: bufferedWords,
            fullText: fullText,
            showCopyAllButton: showCopyAllButton
        ))
    }

    /// Shows the soft Landed pulse and hides automatically after 0.6 s.
    func showLanded() {
        model.liveTypingState = .listening
        show(.landed)
        hide(after: 0.6)
    }

    /// Computes crisp VoiceOver accessibility announcement copy for Live Typing state transitions.
    static func accessibilityAnnouncement(
        for next: LiveTypingState,
        previous: LiveTypingState
    ) -> String? {
        switch (previous, next) {
        case (.live, .held(let count)), (.draining, .held(let count)):
            let noun = count == 1 ? "word" : "words"
            return "Typing paused, holding \(count) \(noun)"
        case (.held, .draining), (.parked, .draining):
            return "Typing resumed"
        default:
            return nil
        }
    }

    /// Posts a VoiceOver accessibility announcement without stealing focus.
    static func announceAccessibility(_ message: String) {
        guard let app = NSApp else { return }
        NSAccessibility.post(
            element: app,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    /// Optional content to restore instead of hiding when idle (e.g. an active or paused narration).
    var idleFallback: (() -> Content?)?

    var isShowingMessage: Bool {
        if case .message = model.content { return true }
        return false
    }

    var isShowingOverlay: Bool {
        switch model.content {
        case .message, .copyPrompt, .parked, .landed: return true
        default: return false
        }
    }

    var isShowingParked: Bool {
        if case .parked = model.content { return true }
        return false
    }

    func privacyClosed() {
        if case .copyPrompt(_, .some) = model.content { hide() }
    }

    var isShowingSpeakerReplay: Bool {
        if case .speaking(_, _, finished: true) = model.content { return true }
        return false
    }

    private enum LatencyPhase: Equatable {
        case transcribing(startedAt: TimeInterval)
        case readAloudStartup(startedAt: TimeInterval)
    }

    let model = HUDModel()
    let panel: NSPanel
    static let bottomSize = CGSize(width: 360, height: 76)
    static let caretSize = CGSize(width: 420, height: 64)
    private var anchor = Anchor.bottom
    private var anchorToken: UInt64 = 0
    private var waiting: Content?
    private var hideWorkItem: DispatchWorkItem?
    private var activeLatencyPhase: LatencyPhase?
    private var latencyCheckWorkItems: [DispatchWorkItem] = []
    private var pressureRefreshTimer: Timer?

    deinit {
        pressureRefreshTimer?.invalidate()
        for work in latencyCheckWorkItems { work.cancel() }
    }

    init() {
        panel = HUDPanel(
            contentRect: NSRect(origin: .zero, size: Self.bottomSize),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.allowsToolTipsWhenApplicationIsInactive = true

        let host = FirstClickHostingView(rootView: HUDView(model: model))
        host.sizingOptions = []
        panel.contentView = host
        // Another Desktop, or other displays: the caret is not where it was.
        FloatingOverlaySpaces.shared.adopt(panel, as: .chip) { [weak self] in self?.releaseCaret() }
    }

    /// The pill sits at the bottom of whichever display the user is working on, unless it is
    /// beside the text caret.
    private func place() {
        if case .caret(let placement) = anchor {
            model.placement = placement
            if panel.frame != placement.frame { panel.setFrame(placement.frame, display: true) }
            return
        }
        model.placement = nil
        guard let visible = FloatingOverlaySpaces.activeScreen()?.visibleFrame else { return }
        let frame = NSRect(
            origin: NSPoint(x: visible.midX - Self.bottomSize.width / 2, y: visible.minY + 6), size: Self.bottomSize)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    // MARK: Beside the text caret

    var isAtCaret: Bool {
        if case .caret = anchor { return true }
        return false
    }

    /// Holds the next recording pill back until `resolveCaret` says where it goes.
    func findCaret() -> UInt64 {
        anchorToken &+= 1
        anchor = .finding(token: anchorToken)
        waiting = nil
        model.words = ""
        return anchorToken
    }

    /// Shows what was held back beside the caret, or at the bottom when `placement` is nil. Only the
    /// first answer to the latest search counts. True when the pill is at the caret.
    @discardableResult
    func resolveCaret(_ token: UInt64, placement: CaretPlacement?) -> Bool {
        guard anchor == .finding(token: token) else { return false }
        anchor = placement.map { .caret($0) } ?? .bottom
        guard let content = waiting else {
            // Hidden again before the caret was found.
            anchor = .bottom
            return false
        }
        waiting = nil
        show(content)
        return isAtCaret
    }

    /// Follows the caret to another line. Small steps along the line are left alone.
    func moveCaret(to placement: CaretPlacement) {
        guard case .caret(let current) = anchor, model.content?.followsCaret == true else { return }
        let moved = abs(current.frame.minY - placement.frame.minY) > 3
            || abs(current.frame.minX - placement.frame.minX) > 120 || current.side != placement.side
        guard moved else { return }
        anchor = .caret(placement)
        place()
    }

    /// Puts the pill back at the bottom of the screen, without the words heard so far.
    func releaseCaret() {
        model.words = ""
        anchor = .bottom
        // A pill on its way out finishes where it is.
        if model.content != nil { place() }
        if let content = waiting {
            waiting = nil
            show(content)
        }
    }

    /// The last words heard, shown only beside the caret.
    func showWords(_ words: String) {
        guard isAtCaret, model.words != words else { return }
        model.words = words
    }

    func show(_ content: Content) {
        hideWorkItem?.cancel()
        if content.followsCaret {
            if case .finding = anchor {
                waiting = content
                return
            }
        } else {
            anchor = .bottom
            waiting = nil
            model.words = ""
        }
        // Also while it is showing: the user may have moved to another display since.
        place()
        if !panel.isVisible || !panel.isOnActiveSpace { panel.orderFrontRegardless() }
        // Clicks pass through the pill except when it has interactive buttons.
        let isInteractive: Bool
        switch content {
        case .listening(handsFree: true, _), .speaking, .copyPrompt, .parked:
            isInteractive = true
        case .listening(handsFree: false, _), .transcribing, .message, .landed:
            isInteractive = false
        }
        panel.ignoresMouseEvents = !isInteractive
        model.content = content
        updatePressureMonitoring(for: content)
    }

    private func clearLatencyWarning() {
        pressureRefreshTimer?.invalidate()
        pressureRefreshTimer = nil
        for work in latencyCheckWorkItems { work.cancel() }
        latencyCheckWorkItems.removeAll(keepingCapacity: false)
        activeLatencyPhase = nil
        if model.resourcePressureReason != nil {
            model.resourcePressureReason = nil
        }
    }

    private func scheduleLatencyChecks(after delays: [TimeInterval]) {
        for delay in delays {
            let work = DispatchWorkItem { [weak self] in
                self?.refreshResourcePressure()
            }
            latencyCheckWorkItems.append(work)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refreshResourcePressure()
        }
        RunLoop.main.add(timer, forMode: .common)
        pressureRefreshTimer = timer
    }

    private func updatePressureMonitoring(for content: Content?) {
        switch content {
        case .transcribing:
            if case .transcribing = activeLatencyPhase {
                return
            }
            clearLatencyWarning()
            let now = ProcessInfo.processInfo.systemUptime
            activeLatencyPhase = .transcribing(startedAt: now)
            scheduleLatencyChecks(after: [
                SystemResourcePressureMonitor.transcribingPressureDelaySeconds,
                SystemResourcePressureMonitor.transcribingUnexplainedSlowDelaySeconds,
            ])
        case .speaking(_, _, finished: false):
            if speakerHasStartedAudioProvider?() == true {
                clearLatencyWarning()
                return
            }
            if case .readAloudStartup = activeLatencyPhase {
                // Keep the existing startup timer running across intermediate speaking updates.
                return
            }
            clearLatencyWarning()
            let now = ProcessInfo.processInfo.systemUptime
            activeLatencyPhase = .readAloudStartup(startedAt: now)
            scheduleLatencyChecks(after: [
                SystemResourcePressureMonitor.readAloudStartupDelaySeconds,
            ])
        case .listening, .speaking(_, _, finished: true), .copyPrompt, .parked, .landed, .message, .none:
            // NEVER show the warning icon during normal recording or idle/finished/status pills.
            clearLatencyWarning()
        }
    }

    /// Draws Yap's orange text caret in place of an SF Symbol (used for "Remembered").
    static let caretSymbol = "yap.caret"

    /// Shows a short message, then fades out.
    func flash(symbol: String, _ title: String, detail: String? = nil, for duration: TimeInterval = 1.6) {
        show(.message(symbol: symbol, title: title, detail: detail))
        hide(after: duration)
    }

    /// Shows an interactive one-click Copy chip when no text input is focused and auto-copy is off.
    /// With a `pass` it goes as soon as something is locked (`privacyClosed`).
    func showCopyPrompt(text: String, for duration: TimeInterval = 6.5, pass: MacPrivacyPass? = nil) {
        show(.copyPrompt(text: text, pass: pass))
        hide(after: duration)
    }

    func hide(after delay: TimeInterval = 0) {
        hideWorkItem?.cancel()
        waiting = nil
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if let fallback = self.idleFallback?() {
                self.show(fallback)
                return
            }
            self.panel.ignoresMouseEvents = true
            self.model.content = nil
            self.updatePressureMonitoring(for: nil)
            // Let the exit animation finish before taking the window off screen.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                guard self.model.content == nil else { return }
                self.panel.orderOut(nil)
                if self.isAtCaret { self.anchor = .bottom }
                self.model.words = ""
            }
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}

/// Never takes keyboard focus, so clicking the stop button leaves your cursor where it was
/// and the text still pastes into the right place.
private final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Lets the stop button work on the first click, without the panel being key first.
final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class HUDModel: ObservableObject {
    @Published var content: HUD.Content?
    @Published var speakerMusicState: Speaker.MusicState = .inactive
    @Published var resourcePressureReason: String?
    @Published var liveTypingState: HUD.LiveTypingHUDState = .listening
    @Published var liveWordNudgeToken: UInt64 = 0
    /// Set while the pill is beside the text caret.
    @Published var placement: CaretPlacement?
    /// The last words heard, not final. Empty at the bottom of the screen.
    @Published var words = ""
    var levelProvider: (() -> Float)?
    var waveformProvider: (() -> [Float])?
    var onStop: (() -> Void)?
    var onToggleSpeakerPause: (() -> Void)?
    var onCycleSpeakerRate: (() -> Void)?
    var onReplaySpeaker: (() -> Void)?
    var onToggleSpeakerMusicMute: (() -> Void)?
    var onSwitchToMeeting: (() -> Void)?
    var onCopyPromptText: ((String, MacPrivacyPass?) -> Void)?
    var onDismissCopyPrompt: (() -> Void)?
    var onActivateParkedOrigin: (() -> Void)?
    var onCopyParkedAll: (() -> Void)?
    var onDismissParked: (() -> Void)?
    /// Pins the animation clock, for rendering frames of the docs GIF.
    var frozenTime: TimeInterval?
}

enum Palette {
    /// The caret orange from the app icon.
    static let accent = Color(red: 1, green: 0.353, blue: 0.122)

    static func ink(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(white: 0.96) : Color(red: 0.071, green: 0.071, blue: 0.071)
    }

    static func paper(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.075, green: 0.075, blue: 0.082) : Color(red: 0.969, green: 0.953, blue: 0.918)
    }
}

struct HUDView: View {
    @ObservedObject var model: HUDModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let placement = model.placement
        ZStack(alignment: placement?.alignment ?? .bottom) {
            if let content = model.content {
                Pill(content: content, model: model)
                    .transition(placement.map { $0.transition(reduceMotion: reduceMotion) } ?? Self.bottomTransition)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: placement?.alignment ?? .bottom)
        .padding(.top, placement?.side == .below ? CaretPlacement.margin : 0)
        .padding(.bottom, placement.map { $0.side == .above ? CaretPlacement.margin : 0 } ?? 18)
        .animation(.spring(response: 0.32, dampingFraction: 0.78), value: model.content)
    }

    private static let bottomTransition = AnyTransition.asymmetric(
        insertion: .scale(scale: 0.4, anchor: .bottom).combined(with: .opacity),
        removal: .scale(scale: 0.85, anchor: .bottom).combined(with: .opacity))
}

extension CaretPlacement {
    var alignment: Alignment {
        switch (side, edge) {
        case (.below, .leading): return .topLeading
        case (.below, .trailing): return .topTrailing
        case (.above, .leading): return .bottomLeading
        case (.above, .trailing): return .bottomTrailing
        }
    }

    /// Grows out of the caret, and shrinks back into it as the text lands.
    func transition(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        let caret = UnitPoint(x: edge == .leading ? 0 : 1, y: side == .below ? 0 : 1)
        return .scale(scale: 0.15, anchor: caret).combined(with: .opacity)
    }
}

private struct Pill: View {
    let content: HUD.Content
    let model: HUDModel
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let ink = Palette.ink(scheme)
        HStack(spacing: 8) {
            switch content {
            case .listening, .transcribing, .speaking:
                let isListening: Bool = {
                    if case .listening = content { return true }
                    return false
                }()
                let isHandsFree: Bool = {
                    if case .listening(let hf, _) = content { return hf }
                    return false
                }()
                let canSwitchToMeeting: Bool = {
                    if case .listening(true, let canSwitch) = content { return canSwitch }
                    return false
                }()
                let speakingState: (paused: Bool, rate: Float, finished: Bool)? = {
                    if case .speaking(let paused, let rate, let finished) = content { return (paused, rate, finished) }
                    return nil
                }()
                let activeLiveState: HUD.LiveTypingHUDState = isListening ? model.liveTypingState : .listening
                let heldOrDrainingInfo: (buffered: Int, appName: String, bundleID: String?, draining: Bool)? = {
                    switch activeLiveState {
                    case .held(let count, let appName, let bundleID):
                        return (count, appName, bundleID, false)
                    case .draining(let count, let appName, let bundleID):
                        return (count, appName, bundleID, true)
                    case .listening, .live:
                        return nil
                    }
                }()
                if let speaking = speakingState {
                    SpeakerMusicIndicatorButton(
                        active: !speaking.paused && !speaking.finished,
                        finished: speaking.finished,
                        musicState: model.speakerMusicState,
                        frozenTime: model.frozenTime,
                        ink: ink,
                        scheme: scheme
                    ) {
                        model.onToggleSpeakerMusicMute?()
                    }
                    .padding(.leading, -8)
                    .transition(.opacity)
                }
                if isHandsFree {
                    StopButton(ink: ink, help: "Stop and paste") { model.onStop?() }
                        .padding(.leading, -8)
                        .padding(.trailing, 2)
                        .transition(.scale(scale: 0.3).combined(with: .opacity))
                }
                if let info = heldOrDrainingInfo {
                    OriginAppIconView(bundleID: info.bundleID, ink: ink)
                        .padding(.leading, isHandsFree ? 0 : -4)
                        .transition(.opacity)
                }
                Waveform(
                    model: model,
                    busy: content == .transcribing,
                    paused: (speakingState?.paused ?? false) || (speakingState?.finished ?? false),
                    liveState: activeLiveState,
                    wordNudgeToken: model.liveWordNudgeToken,
                    reduceMotion: reduceMotion,
                    ink: ink
                )
                    .frame(width: Waveform.width + (activeLiveState == .listening ? 0 : 2.5), height: 18)
                    .transition(.opacity)
                if let info = heldOrDrainingInfo, info.buffered > 0 {
                    InkBeadsView(
                        bufferedWords: info.buffered,
                        draining: info.draining,
                        reduceMotion: reduceMotion
                    )
                    .padding(.leading, -4)
                    .transition(.opacity)
                }
                if speakingState == nil, !model.words.isEmpty {
                    // Not final: what is pasted may differ, so it is drawn lighter than text.
                    Text(model.words)
                        .font(.system(size: 12.5))
                        .foregroundStyle(ink.opacity(0.72))
                        .lineLimit(1)
                        .truncationMode(.head)
                        .accessibilityHidden(true)
                        .transition(.opacity)
                }
                if !(speakingState?.finished ?? false), let pressureReason = model.resourcePressureReason {
                    ResourcePressureIndicator(reason: pressureReason, scheme: scheme)
                        .transition(.opacity)
                }
                if canSwitchToMeeting {
                    ContinueAsMeetingButton(ink: ink) { model.onSwitchToMeeting?() }
                        .padding(.leading, 2)
                        .padding(.trailing, -8)
                        .transition(.scale(scale: 0.3).combined(with: .opacity))
                } else if let speaking = speakingState {
                    HStack(spacing: 4) {
                        if speaking.finished {
                            SpeakerReplayButton(ink: ink) {
                                model.onReplaySpeaker?()
                            }
                        } else {
                            SpeakerPauseButton(paused: speaking.paused, ink: ink) {
                                model.onToggleSpeakerPause?()
                            }
                        }
                        SpeakerRateButton(rate: speaking.rate, ink: ink) {
                            model.onCycleSpeakerRate?()
                        }
                        if speaking.finished {
                            SpeakerDismissButton(ink: ink) {
                                model.onStop?()
                            }
                        } else {
                            StopButton(ink: ink, help: "Stop reading") {
                                model.onStop?()
                            }
                        }
                    }
                    .padding(.leading, 2)
                    .padding(.trailing, -8)
                    .transition(.scale(scale: 0.3).combined(with: .opacity))
                }
            case .copyPrompt(let text, let pass):
                HStack(spacing: 5) {
                    CopyPromptActionButton(text: text) {
                        model.onCopyPromptText?(text, pass)
                    }
                    CopyPromptDismissButton(ink: ink) {
                        model.onDismissCopyPrompt?()
                    }
                }
                .padding(.horizontal, -8)
            case .parked(let originAppName, let originBundleID, let bufferedWords, _, let showCopyAllButton):
                let drainingParkedWords: Int? = {
                    if case .draining(let rem, _, _) = model.liveTypingState { return rem }
                    return nil
                }()
                let isDrainingParked = drainingParkedWords != nil
                let shownBufferedWords = drainingParkedWords ?? bufferedWords
                HStack(spacing: 7) {
                    Button {
                        model.onActivateParkedOrigin?()
                    } label: {
                        HStack(spacing: 6) {
                            OriginAppIconView(bundleID: originBundleID, ink: ink)
                            ZStack {
                                if isDrainingParked {
                                    Capsule()
                                        .fill(Palette.accent.opacity(0.85))
                                        .frame(width: 3.2, height: 16)
                                }
                                Capsule()
                                    .strokeBorder(Palette.accent, lineWidth: 1.25)
                                    .frame(width: 3.2, height: 16)
                            }
                            .animation(reduceMotion ? .easeInOut(duration: 0.14) : .easeOut(duration: 0.18), value: isDrainingParked)
                            .accessibilityHidden(true)
                            if shownBufferedWords > 0 {
                                InkBeadsView(
                                    bufferedWords: shownBufferedWords,
                                    draining: isDrainingParked,
                                    reduceMotion: reduceMotion
                                )
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Return to \(originAppName) to finish")
                    .accessibilityLabel("Return to \(originAppName) to finish typing \(shownBufferedWords) held \(shownBufferedWords == 1 ? "word" : "words")")

                    if showCopyAllButton && !isDrainingParked {
                        ParkedCopyAllButton {
                            model.onCopyParkedAll?()
                        }
                    }
                    if !isDrainingParked {
                        CopyPromptDismissButton(ink: ink) {
                            model.onDismissParked?()
                        }
                    }
                }
                .padding(.leading, -4)
                .padding(.trailing, isDrainingParked ? -2 : -8)
                .help("Return to \(originAppName) to finish")
            case .landed:
                LandedCaretPulseView(reduceMotion: reduceMotion)
            case .message(let symbol, let title, let detail):
                if symbol == HUD.caretSymbol {
                    Capsule()
                        .fill(Palette.accent)
                        .frame(width: 2, height: 13)
                        .padding(.horizontal, 2)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Palette.accent)
                }
                HStack(spacing: 6) {
                    Text(title)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let detail {
                        Text(detail)
                            .foregroundStyle(ink.opacity(0.5))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .font(.system(size: 12.5))
                .foregroundStyle(ink)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 32)
        .background(Palette.paper(scheme), in: Capsule())
        .overlay(
            Capsule().strokeBorder(scheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.08), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.16), radius: 12, y: 5)
        .padding(.horizontal, 10)
        .animation(.easeInOut(duration: 0.22), value: model.resourcePressureReason)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: model.words)
        .animation(reduceMotion ? .easeInOut(duration: 0.16) : .spring(response: 0.24, dampingFraction: 0.82), value: model.liveTypingState)
    }
}

// MARK: - Live Typing HUD Ink Beads, Origin Icon & Parked/Landed Views

/// Pure layout calculator for Live Typing ink beads (max 5 dots, then a subtle overflow bar).
enum InkBeadsLayout {
    static let maxIndividualBeads = 5

    struct Spec: Equatable, Sendable {
        let beadCount: Int
        let showOverflowBar: Bool
    }

    static func compute(bufferedWords: Int) -> Spec {
        let clamped = max(0, bufferedWords)
        return Spec(
            beadCount: min(clamped, maxIndividualBeads),
            showOverflowBar: clamped > maxIndividualBeads
        )
    }
}

private enum OriginAppIconCache {
    @MainActor private static var icons: [String: NSImage] = [:]

    @MainActor
    static func icon(for bundleID: String?) -> NSImage? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        if let cached = icons[bundleID] { return cached }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return nil
        }
        let img = NSWorkspace.shared.icon(forFile: url.path)
        img.size = NSSize(width: 14, height: 14)
        icons[bundleID] = img
        return img
    }
}

private struct OriginAppIconView: View {
    let bundleID: String?
    let ink: Color

    var body: some View {
        Group {
            if let nsImage = OriginAppIconCache.icon(for: bundleID) {
                Image(nsImage: nsImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 14, height: 14)
                    .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
            } else {
                Image(systemName: "app.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(ink.opacity(0.65))
                    .frame(width: 14, height: 14)
            }
        }
        .accessibilityHidden(true)
    }
}

private struct InkBeadsView: View {
    let bufferedWords: Int
    let draining: Bool
    let reduceMotion: Bool

    var body: some View {
        let spec = InkBeadsLayout.compute(bufferedWords: bufferedWords)
        HStack(spacing: 2.5) {
            ForEach(0..<spec.beadCount, id: \.self) { _ in
                Circle()
                    .fill(Palette.accent)
                    .frame(width: 3.5, height: 3.5)
            }
            if spec.showOverflowBar {
                Capsule()
                    .fill(Palette.accent.opacity(0.68))
                    .frame(width: 9, height: 2.5)
            }
        }
        .offset(x: draining && !reduceMotion ? -2.5 : 0)
        .opacity(draining ? 0.85 : 1.0)
        .animation(
            reduceMotion ? .easeInOut(duration: 0.14) : .spring(response: 0.22, dampingFraction: 0.8),
            value: bufferedWords
        )
        .animation(
            reduceMotion ? .easeInOut(duration: 0.14) : .easeOut(duration: 0.18),
            value: draining
        )
        .accessibilityHidden(true)
    }
}

private struct ParkedCopyAllButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text("Copy all")
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background(Capsule().fill(Palette.accent.opacity(hovering ? 0.90 : 1.0)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Copy all text to clipboard")
        .accessibilityLabel("Copy all")
    }
}

private struct LandedCaretPulseView: View {
    let reduceMotion: Bool
    @State private var pulsed = false

    var body: some View {
        ZStack {
            if !reduceMotion {
                Capsule()
                    .fill(Palette.accent.opacity(pulsed ? 0.0 : 0.35))
                    .frame(width: 3.0, height: 16)
                    .scaleEffect(pulsed ? 2.1 : 1.0)
            }
            Capsule()
                .fill(Palette.accent.opacity(pulsed ? 0.88 : 1.0))
                .frame(width: 2.5, height: 16)
                .scaleEffect(reduceMotion ? 1.0 : (pulsed ? 1.08 : 1.0))
        }
        .padding(.horizontal, 4)
        .onAppear {
            withAnimation(.easeOut(duration: 0.42)) {
                pulsed = true
            }
        }
        .accessibilityLabel("Typing finished")
    }
}

/// Compact warm-amber warning badge tucked into the dictation/transcribing and Read Aloud pills
/// whenever macOS thermal throttling, Low Power Mode, heavy CPU load, or background transcript
/// migration may make processing slightly slower.
private struct ResourcePressureIndicator: View {
    let reason: String
    let scheme: ColorScheme

    private var amber: Color {
        scheme == .dark
            ? Color(red: 0.98, green: 0.70, blue: 0.20)
            : Color(red: 0.85, green: 0.50, blue: 0.04)
    }

    var body: some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(amber)
            .frame(width: 14, height: 18)
            .contentShape(Rectangle())
            .help(reason)
            .accessibilityLabel("Resource limitation: \(reason)")
    }
}

/// Promotes an in-progress hands-free dictation take into a live meeting note without losing audio.
private struct ContinueAsMeetingButton: View {
    let ink: Color
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(ink.opacity(hovering ? 0.16 : 0.08))
                Image(systemName: "note.text")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(hovering ? Palette.accent : ink.opacity(0.82))
            }
            .frame(width: 22, height: 22)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Continue as Meeting Note")
        .accessibilityLabel("Continue as meeting note")
    }
}

/// Copies dictated text on demand when no text field was focused and auto-copy is off.
private struct CopyPromptActionButton: View {
    let text: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let preview = text.count > 48 ? String(text.prefix(47)) + "…" : text
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "doc.on.clipboard.fill")
                    .font(.system(size: 10, weight: .semibold))
                Text("Copy to clipboard")
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .frame(height: 22)
            .background(Capsule().fill(Palette.accent.opacity(hovering ? 0.92 : 1.0)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Copy “\(preview)” to clipboard")
        .accessibilityLabel("Copy to clipboard")
    }
}

private struct CopyPromptDismissButton: View {
    let ink: Color
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(ink.opacity(hovering ? 0.16 : 0.08))
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(ink.opacity(hovering ? 0.9 : 0.55))
            }
            .frame(width: 20, height: 20)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Dismiss")
        .accessibilityLabel("Dismiss")
    }
}

/// Leading speaker indicator on the Read Aloud pill. When background music fades in, blooms a soft
/// pulsing harmonic ring and shimmering mini `music.note` badge in sync with `musicState.fadeProgress`,
/// and lets the user click to mute/unmute background music without interrupting voice playback.
private struct SpeakerMusicIndicatorButton: View {
    let active: Bool
    let finished: Bool
    let musicState: Speaker.MusicState
    let frozenTime: TimeInterval?
    let ink: Color
    let scheme: ColorScheme
    let onToggleMusicMute: () -> Void
    @State private var hovering = false

    private var musicActive: Bool {
        musicState.isActive && !finished
    }

    private var bloom: CGFloat {
        CGFloat(min(1, max(0, musicState.fadeProgress)))
    }

    private var musicPlaying: Bool {
        musicActive && !musicState.isMuted && active && bloom > 0.005
    }

    var body: some View {
        let content = TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !musicPlaying)) { timeline in
            let time = frozenTime ?? timeline.date.timeIntervalSinceReferenceDate
            let breath = musicPlaying ? CGFloat(0.5 + 0.5 * sin(time * 2.4)) : 0
            let pulse = musicPlaying ? CGFloat((time * 0.42).truncatingRemainder(dividingBy: 1.0)) : 0
            let noteFloat = musicPlaying ? CGFloat(-0.8 * sin(time * 3.1)) : 0
            let showBadge = musicActive && (bloom > 0.005 || musicState.isMuted)

            ZStack {
                if musicPlaying {
                    // Expanding harmonic halo that blooms smoothly with musicFadeProgress.
                    Circle()
                        .stroke(Palette.accent.opacity(bloom * (1.0 - pulse) * 0.34), lineWidth: 1.0)
                        .scaleEffect(1.0 + 0.28 * pulse)
                    // Gentle breathing accent ring.
                    Circle()
                        .strokeBorder(Palette.accent.opacity(bloom * (0.28 + 0.24 * breath)), lineWidth: 1.15)
                        .scaleEffect(1.0 + 0.07 * breath * bloom)
                }

                Circle()
                    .fill(
                        active
                            ? Palette.accent.opacity(
                                hovering && musicActive
                                    ? 0.26
                                    : (0.16 + (musicPlaying ? 0.06 * bloom : 0)))
                            : ink.opacity(hovering && musicActive ? 0.14 : 0.08)
                    )

                Image(systemName: active ? "speaker.wave.2.fill" : "speaker.wave.1.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(active ? Palette.accent : ink.opacity(0.55))

                if showBadge {
                    let badgeOpacity = musicState.isMuted ? max(0.75, bloom) : bloom
                    let badgeScale: CGFloat = musicState.isMuted
                        ? 1.0
                        : (0.72 + 0.28 * bloom + (musicPlaying ? 0.06 * breath : 0))
                    ZStack {
                        Circle()
                            .fill(Palette.paper(scheme))
                            .overlay(
                                Circle().strokeBorder(
                                    musicState.isMuted
                                        ? ink.opacity(0.20)
                                        : Palette.accent.opacity(0.45),
                                    lineWidth: 0.75
                                )
                            )
                        Image(systemName: "music.note")
                            .font(.system(size: 6.2, weight: .bold))
                            .foregroundStyle(
                                musicState.isMuted
                                    ? ink.opacity(0.42)
                                    : (active ? Palette.accent : ink.opacity(0.55))
                            )
                        if musicState.isMuted {
                            // Crisp diagonal slash over the dimmed note when background music is muted.
                            Capsule()
                                .fill(Palette.paper(scheme))
                                .frame(width: 9.5, height: 2.2)
                                .rotationEffect(.degrees(-45))
                            Capsule()
                                .fill(ink.opacity(0.68))
                                .frame(width: 9.0, height: 1.1)
                                .rotationEffect(.degrees(-45))
                        }
                    }
                    .frame(width: 11, height: 11)
                    .scaleEffect(badgeScale)
                    .opacity(badgeOpacity)
                    .offset(x: 8.5, y: -7.5 + noteFloat)
                }
            }
            .frame(width: 22, height: 22)
            .contentShape(Circle().inset(by: -3))
        }
        .animation(.easeOut(duration: 0.18), value: musicState.isMuted)
        .animation(.easeOut(duration: 0.18), value: musicActive)

        if musicActive {
            let label = musicState.isMuted ? "Unmute background music" : "Mute background music"
            Button(action: onToggleMusicMute) {
                content
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help(label)
            .accessibilityLabel(label)
        } else {
            content
        }
    }
}

/// Pauses or resumes active clipboard narration.
private struct SpeakerPauseButton: View {
    let paused: Bool
    let ink: Color
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(
                    paused
                        ? Palette.accent.opacity(hovering ? 0.24 : 0.14)
                        : ink.opacity(hovering ? 0.16 : 0.08)
                )
                Image(systemName: paused ? "play.fill" : "pause.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(paused || hovering ? Palette.accent : ink.opacity(0.84))
                    .offset(x: paused ? 0.5 : 0)
            }
            .frame(width: 22, height: 22)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(paused ? "Resume reading" : "Pause reading")
        .accessibilityLabel(paused ? "Resume reading" : "Pause reading")
    }
}

/// Replays the just-finished narration during the brief post-playback window.
private struct SpeakerReplayButton: View {
    let ink: Color
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(Palette.accent.opacity(hovering ? 0.26 : 0.16))
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Palette.accent)
            }
            .frame(width: 22, height: 22)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Replay")
        .accessibilityLabel("Replay")
    }
}

/// Dismisses the post-playback replay pill immediately.
private struct SpeakerDismissButton: View {
    let ink: Color
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(ink.opacity(hovering ? 0.16 : 0.08))
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(ink.opacity(hovering ? 0.9 : 0.6))
            }
            .frame(width: 22, height: 22)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Dismiss")
        .accessibilityLabel("Dismiss")
    }
}

/// Cycles clipboard narration playback speed (1×, 1.25×, 1.5×, 1.75×, 2×).
private struct SpeakerRateButton: View {
    let rate: Float
    let ink: Color
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let boosted = rate > 1.01
        let label = Speaker.formatRate(rate)
        Button(action: action) {
            Text(label)
                .onOneLine()
                .font(.system(size: 10, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(boosted || hovering ? Palette.accent : ink.opacity(0.82))
                .padding(.horizontal, 6)
                .frame(height: 22)
                .background(
                    Capsule().fill(
                        boosted
                            ? Palette.accent.opacity(hovering ? 0.22 : 0.12)
                            : ink.opacity(hovering ? 0.16 : 0.08)
                    )
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Playback speed (\(label)) — click to cycle")
        .accessibilityLabel("Playback speed \(label)")
    }
}

/// Ends a hands-free take or narration: an orange stop square in a soft ring.
private struct StopButton: View {
    let ink: Color
    var help: String = "Stop and paste"
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(ink.opacity(hovering ? 0.16 : 0.08))
                RoundedRectangle(cornerRadius: 2.5).fill(Palette.accent).frame(width: 9, height: 9)
            }
            .frame(width: 22, height: 22)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Your voice flowing into a text cursor: each bar maps directly to a live slice of recorded audio
/// (newest right beside the orange caret, trailing leftward as you speak). While transcribing they
/// settle into dots that run toward the caret.
private struct Waveform: View {
    static let barCount = AudioWaveformBuffer.barCount
    static let barWidth: CGFloat = 2.5
    static let spacing: CGFloat = 2.5
    static let caretGap: CGFloat = 5
    static let zeroBars: [CGFloat] = Array(repeating: 0, count: barCount)
    static var width: CGFloat {
        CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * spacing + caretGap + barWidth
    }

    let model: HUDModel
    let busy: Bool
    var paused: Bool = false
    var liveState: HUD.LiveTypingHUDState = .listening
    var wordNudgeToken: UInt64 = 0
    var reduceMotion: Bool = false
    let ink: Color
    @State private var motion = Motion()

    var body: some View {
        let shouldPause = model.content == nil || (paused && !busy)
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: shouldPause)) { timeline in
            Canvas { context, size in
                let time = model.frozenTime ?? timeline.date.timeIntervalSinceReferenceDate
                let targets = (busy || paused) ? Self.zeroBars : sampleBars()
                motion.advance(
                    to: time,
                    targets: targets,
                    busy: busy,
                    liveState: liveState,
                    wordNudgeToken: wordNudgeToken,
                    reduceMotion: reduceMotion
                )
                draw(in: &context, size: size, time: time)
            }
        }
    }

    private func sampleBars() -> [CGFloat] {
        if let raw = model.waveformProvider?() {
            if raw.count == Self.barCount {
                return raw.map { min(1, max(0, CGFloat($0))) }
            }
            var out = Self.zeroBars
            let offset = max(0, Self.barCount - raw.count)
            for i in 0..<min(raw.count, Self.barCount) {
                out[offset + i] = min(1, max(0, CGFloat(raw[raw.count - min(raw.count, Self.barCount) + i])))
            }
            return out
        }
        // Fallback if a caller only wired a scalar level provider (e.g. legacy static previews).
        let scalar = min(1, max(0, CGFloat(model.levelProvider?() ?? 0)))
        guard scalar > 0.001 else { return Self.zeroBars }
        let shaped = pow(scalar, 0.7)
        return (0..<Self.barCount).map { idx in
            let pos = CGFloat(idx) / CGFloat(Self.barCount - 1)
            return min(1, shaped * (0.55 + 0.45 * sin(.pi * pos)))
        }
    }

    private func draw(in context: inout GraphicsContext, size: CGSize, time: TimeInterval) {
        let count = Waveform.barCount
        let dot = Waveform.barWidth
        var x: CGFloat = 0
        for index in 0..<count {
            let position = CGFloat(index) / CGFloat(count - 1)
            let barLevel = motion.bars[index]
            let height: CGFloat
            let opacity: CGFloat
            if paused {
                height = dot + (size.height - dot) * min(1, barLevel * 0.5)
                opacity = 0.24 + 0.32 * position
            } else {
                let wave = CGFloat(max(0, sin(time * 8 - Double(index) * 0.8)))
                height = dot + (size.height - dot) * min(1, barLevel * (1 - motion.busy))
                opacity = (0.3 + 0.7 * position) * (1 - motion.busy) + (0.2 + 0.8 * wave) * motion.busy
            }
            let rect = CGRect(x: x, y: (size.height - height) / 2, width: dot, height: height)
            context.fill(Capsule().path(in: rect), with: .color(ink.opacity(opacity)))
            x += dot + Waveform.spacing
        }

        // Caret shape adapts to Live Typing state:
        // - Listening: blinking solid orange caret (existing).
        // - Live: steady solid orange caret with a tiny 1.5 pt micro-nudge per landed word.
        // - Held: hollow outline caret (stroke only).
        // - Draining: outline caret filling back in smoothly.
        let caretBaseX = x - Waveform.spacing + Waveform.caretGap
        switch liveState {
        case .listening:
            let blink = 0.5 + 0.5 * CGFloat(cos(time * 2 * .pi / 1.1))
            let caretOpacity = paused ? 0.35 : ((0.3 + 0.7 * blink) * (1 - motion.busy) + motion.busy)
            let caret = CGRect(x: caretBaseX, y: 0, width: dot, height: size.height)
            context.fill(Capsule().path(in: caret), with: .color(Palette.accent.opacity(caretOpacity)))

        case .live:
            let caret = CGRect(x: caretBaseX + motion.wordNudgeOffset, y: 0, width: dot, height: size.height)
            context.fill(Capsule().path(in: caret), with: .color(Palette.accent))

        case .held:
            let hollowWidth: CGFloat = 3.2
            let caret = CGRect(x: caretBaseX, y: 0.5, width: hollowWidth, height: size.height - 1.0)
            context.stroke(
                Capsule().path(in: caret),
                with: .color(Palette.accent),
                style: StrokeStyle(lineWidth: 1.2)
            )

        case .draining:
            let hollowWidth: CGFloat = 3.2
            let caret = CGRect(x: caretBaseX, y: 0.5, width: hollowWidth, height: size.height - 1.0)
            let fillOpacity = min(1.0, max(0.35, motion.drainFill))
            context.fill(Capsule().path(in: caret), with: .color(Palette.accent.opacity(fillOpacity)))
            context.stroke(
                Capsule().path(in: caret),
                with: .color(Palette.accent),
                style: StrokeStyle(lineWidth: 1.1)
            )
        }
    }

    /// Eases each bar independently with a snappy attack and smooth release so real audio
    /// transients respond immediately while gliding cleanly at 60 fps.
    private final class Motion {
        private(set) var bars: [CGFloat] = Array(repeating: 0, count: Waveform.barCount)
        private(set) var busy: CGFloat = 0
        private(set) var wordNudgeOffset: CGFloat = 0
        private(set) var drainFill: CGFloat = 0
        private var lastWordNudgeToken: UInt64 = 0
        private var last: TimeInterval?

        func advance(
            to time: TimeInterval,
            targets: [CGFloat],
            busy isBusy: Bool,
            liveState: HUD.LiveTypingHUDState,
            wordNudgeToken: UInt64,
            reduceMotion: Bool
        ) {
            if wordNudgeToken != lastWordNudgeToken {
                lastWordNudgeToken = wordNudgeToken
                if !reduceMotion {
                    wordNudgeOffset = 1.5
                }
            }

            let targetDrainFill: CGFloat = {
                if case .draining = liveState { return 1.0 }
                return 0.0
            }()

            guard let last else {
                for i in 0..<Waveform.barCount {
                    bars[i] = i < targets.count ? targets[i] : 0
                }
                busy = isBusy ? 1 : 0
                drainFill = targetDrainFill
                self.last = time
                return
            }
            let delta = min(0.1, max(0, time - last))
            self.last = time
            for i in 0..<Waveform.barCount {
                let target = i < targets.count ? targets[i] : 0
                let tau = target > bars[i] ? 0.024 : 0.085
                bars[i] += (target - bars[i]) * (1 - exp(-delta / tau))
            }
            busy += ((isBusy ? 1 : 0) - busy) * (1 - exp(-delta / 0.12))
            if wordNudgeOffset > 0.01 {
                wordNudgeOffset *= exp(-delta / 0.07)
            } else {
                wordNudgeOffset = 0
            }
            let fillTau: CGFloat = reduceMotion ? 0.06 : 0.16
            drainFill += (targetDrainFill - drainFill) * (1 - exp(-delta / fillTau))
        }
    }
}

// MARK: - Meeting Floating Chip (Independent from Dictation Pill)

/// Separate, draggable floating chip for active meeting recordings so hold-to-talk dictation
/// keeps the bottom-center pill completely free and works simultaneously during a meeting.
final class MeetingHUD {
    var levelProvider: (() -> Float)? {
        get { model.levelProvider }
        set { model.levelProvider = newValue }
    }

    var onOpen: (() -> Void)? {
        get { model.onOpen }
        set { model.onOpen = newValue }
    }

    var onStop: (() -> Void)? {
        get { model.onStop }
        set { model.onStop = newValue }
    }

    var onMinimize: (() -> Void)? {
        get { model.onMinimize }
        set { model.onMinimize = newValue }
    }

    var onTogglePause: (() -> Void)? {
        get { model.onTogglePause }
        set { model.onTogglePause = newValue }
    }

    var onNotesChange: ((String) -> Void)? {
        get { model.onNotesChange }
        set { model.onNotesChange = newValue }
    }

    /// Bookmark button on the pill (instant, no focus change).
    var onBookmark: (() -> Void)? {
        get { model.onBookmark }
        set { model.onBookmark = newValue }
    }

    /// "Bookmark + Note" from the pill's bookmark context menu.
    var onBookmarkWithNote: (() -> Void)? {
        get { model.onBookmarkWithNote }
        set { model.onBookmarkWithNote = newValue }
    }

    /// Called when the Quick-Note composer closes: the typed note, or nil to keep a pure bookmark.
    var onComposerCommit: ((_ momentId: String, _ note: String?) -> Void)?

    /// Current meeting clock for the drawer's "stamp" button.
    var clockProvider: (() -> String)? {
        get { model.clockProvider }
        set { model.clockProvider = newValue }
    }

    var isComposerOpen: Bool { model.composer != nil }

    private static let savedOriginXKey = "yap.meetingHUD.originX"
    private static let savedOriginYKey = "yap.meetingHUD.originY"
    static let compactPanelSize = NSSize(width: 226, height: 48)
    static let expandedPanelSize = NSSize(width: 324, height: 274)
    static let composerPanelSize = NSSize(width: 324, height: 108)

    private let model = MeetingHUDModel()
    let panel: MeetingHUDPanel
    private var compactSize: NSSize = MeetingHUD.compactPanelSize
    private var savedOrigin: NSPoint?
    private var dragStartMouse: NSPoint?
    private var dragStartOrigin: NSPoint?
    private var didDrag = false

    init() {
        panel = MeetingHUDPanel(
            contentRect: NSRect(origin: .zero, size: Self.compactPanelSize),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.allowsToolTipsWhenApplicationIsInactive = true
        // Handled explicitly via screen-coordinate drag gesture so click-to-open and smooth drag never conflict.
        panel.isMovableByWindowBackground = false
        FloatingOverlaySpaces.shared.adopt(panel, as: .chip) { [weak self] in self?.keepOnScreen() }
        panel.onEscapeKey = { [weak self] in
            guard let self else { return }
            if self.model.composer != nil {
                self.commitComposer(keepText: false)
            } else {
                self.setNotesExpanded(false)
            }
        }

        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.savedOriginXKey) != nil,
           defaults.object(forKey: Self.savedOriginYKey) != nil
        {
            savedOrigin = NSPoint(
                x: defaults.double(forKey: Self.savedOriginXKey),
                y: defaults.double(forKey: Self.savedOriginYKey))
        }

        let host = FirstClickHostingView(rootView: MeetingHUDView(model: model))
        host.sizingOptions = []
        panel.contentView = host

        model.onDragChanged = { [weak self] mouse in
            self?.handleDragChanged(mouseLocation: mouse)
        }
        model.onDragEnded = { [weak self] mouse in
            self?.handleDragEnded(mouseLocation: mouse)
        }
        model.onToggleNotesExpanded = { [weak self] in
            guard let self else { return }
            self.setNotesExpanded(!self.model.notesExpanded)
        }
        model.onCollapseNotes = { [weak self] in
            self?.setNotesExpanded(false)
        }
        model.onCompactChipWidthChanged = { [weak self] width in
            self?.handleCompactChipWidth(width)
        }
        model.onComposerSubmit = { [weak self] in
            self?.commitComposer(keepText: true)
        }
        model.onComposerCancel = { [weak self] in
            self?.commitComposer(keepText: false)
        }
    }

    /// Briefly shows `Marked · 14:22` on the pill without taking focus.
    func flashMarked(clock: String, merged: Bool = false) {
        let token = UUID()
        model.markBadge = MeetingHUDModel.MarkBadge(text: merged ? "Extended" : "Marked", clock: clock, token: token)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
            guard let self, self.model.markBadge?.token == token else { return }
            self.model.markBadge = nil
        }
    }

    /// Opens the timestamped Quick-Note composer attached to the pill for `momentId`.
    /// `hint` names how to dictate (e.g. "hold fn to dictate").
    func openComposer(momentId: String, clock: String, hint: String) {
        if let open = model.composer, open.momentId != momentId {
            // A second note shortcut while composing: keep whatever was typed on the first moment.
            commitComposer(keepText: true)
        }
        if model.notesExpanded { setNotesExpanded(false) }
        model.composerText = ""
        model.composer = MeetingHUDModel.Composer(momentId: momentId, clock: clock, hint: hint)
        resizePanel(focus: true)
    }

    /// Closes the composer. With `keepText`, a non-empty note is saved; otherwise the moment stays a
    /// pure bookmark.
    func commitComposer(keepText: Bool) {
        guard let composer = model.composer else { return }
        let text = model.composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        model.composer = nil
        model.composerText = ""
        resizePanel(focus: false)
        onComposerCommit?(composer.momentId, keepText && !text.isEmpty ? text : nil)
    }

    private func currentPanelSize() -> NSSize {
        if model.notesExpanded { return Self.expandedPanelSize }
        if model.composer != nil { return Self.composerPanelSize }
        return compactSize
    }

    private func resizePanel(focus: Bool) {
        let oldFrame = panel.frame
        let newSize = currentPanelSize()
        let origin = Self.anchoredOrigin(from: oldFrame, to: newSize, visibleFrames: NSScreen.screens.map(\.visibleFrame))
        panel.allowsKeyFocus = focus
        panel.setFrame(NSRect(origin: origin, size: newSize), display: true)
        if focus {
            panel.makeKeyAndOrderFront(nil)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.model.composer != nil || self.model.notesExpanded else { return }
                self.panel.makeKeyAndOrderFront(nil)
            }
        } else {
            panel.resignKey()
        }
    }

    func show(
        elapsed: String,
        dualChannel: Bool,
        title: String,
        isPaused: Bool = false,
        systemAudioWarning: Bool = false,
        notes: String? = nil
    ) {
        model.elapsed = elapsed
        model.dualChannel = dualChannel
        model.title = title
        model.isPaused = isPaused
        model.systemAudioWarning = systemAudioWarning
        if let notes, model.notes != notes {
            model.notes = notes
        }
        model.visible = true
        panel.ignoresMouseEvents = false
        if !panel.isVisible {
            if !placeAtSavedOrigin() {
                let visibleFrames = NSScreen.screens.map(\.visibleFrame)
                let size = currentPanelSize()
                let visible = FloatingOverlaySpaces.activeScreen()?.visibleFrame ?? .zero
                // Sit slightly below top-right macOS Notification Center banners.
                let defaultOrigin = NSPoint(
                    x: visible.maxX - size.width - 14,
                    y: visible.maxY - size.height - 68)
                let clamped = Self.clampedOrigin(defaultOrigin, panelSize: size, visibleFrames: visibleFrames)
                panel.setFrame(NSRect(origin: clamped, size: size), display: true)
            }
            if model.notesExpanded || model.composer != nil {
                panel.allowsKeyFocus = true
                panel.makeKeyAndOrderFront(nil)
            } else {
                panel.allowsKeyFocus = false
                panel.orderFrontRegardless()
            }
        } else if !panel.isOnActiveSpace {
            // This runs every second of a meeting, so it never takes the keyboard.
            keepOnScreen()
            panel.orderFrontRegardless()
        }
    }

    /// Puts the chip where the user last dragged it, or as near as the displays allow. False when
    /// they never moved it.
    private func placeAtSavedOrigin() -> Bool {
        guard let compactOrigin = savedOrigin else { return false }
        let visibleFrames = NSScreen.screens.map(\.visibleFrame)
        let size = currentPanelSize()
        let compactRect = NSRect(origin: compactOrigin, size: compactSize)
        let clamped = (model.notesExpanded || model.composer != nil)
            ? Self.anchoredOrigin(from: compactRect, to: size, visibleFrames: visibleFrames)
            : Self.clampedOrigin(compactOrigin, panelSize: size, visibleFrames: visibleFrames)
        panel.setFrame(NSRect(origin: clamped, size: size), display: true)
        return true
    }

    /// After a Space or display change: back to its own place, or just inside the nearest display.
    /// The chip stays on the display the user keeps it on; it is on every Space there.
    private func keepOnScreen() {
        guard dragStartMouse == nil, !placeAtSavedOrigin() else { return }
        panel.setFrameOrigin(Self.clampedOrigin(
            panel.frame.origin, panelSize: panel.frame.size, visibleFrames: NSScreen.screens.map(\.visibleFrame)))
    }

    /// Synchronizes external note edits (e.g. from the main Yap window) into the floating HUD overlay.
    func syncNotes(_ text: String) {
        if model.notes != text {
            model.notes = text
        }
    }

    private func handleCompactChipWidth(_ chipWidth: CGFloat) {
        guard chipWidth > 40 else { return }
        // Match the panel tightly to the visible compact chip (+ 12 pt total horizontal shadow padding)
        // so the user can drag flush to BOTH the left and right edges of any display.
        let targetWidth = min(Self.expandedPanelSize.width, max(196, ceil(chipWidth) + 12))
        guard abs(targetWidth - compactSize.width) >= 1 else { return }
        compactSize.width = targetWidth
        guard !model.notesExpanded, model.composer == nil else { return }
        let oldFrame = panel.frame
        let newSize = compactSize
        let origin = Self.anchoredOrigin(
            from: oldFrame,
            to: newSize,
            visibleFrames: NSScreen.screens.map(\.visibleFrame))
        panel.setFrame(NSRect(origin: origin, size: newSize), display: true)
    }

    func setNotesExpanded(_ expanded: Bool) {
        guard model.notesExpanded != expanded else { return }
        if expanded, model.composer != nil { commitComposer(keepText: true) }
        let oldFrame = panel.frame
        let newSize = expanded ? Self.expandedPanelSize : compactSize
        let clamped = Self.anchoredOrigin(
            from: oldFrame,
            to: newSize,
            visibleFrames: NSScreen.screens.map(\.visibleFrame))

        model.notesExpanded = expanded
        panel.allowsKeyFocus = expanded
        panel.setFrame(NSRect(origin: clamped, size: newSize), display: true)

        if expanded {
            panel.makeKeyAndOrderFront(nil)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.model.notesExpanded else { return }
                self.panel.makeKeyAndOrderFront(nil)
            }
        } else {
            panel.resignKey()
        }
    }

    func hide() {
        dragStartMouse = nil
        dragStartOrigin = nil
        didDrag = false
        if model.composer != nil {
            commitComposer(keepText: true)
        }
        if model.notesExpanded {
            setNotesExpanded(false)
        }
        model.markBadge = nil
        panel.allowsKeyFocus = false
        model.visible = false
        panel.ignoresMouseEvents = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, !self.model.visible else { return }
            self.panel.orderOut(nil)
        }
    }

    private func handleDragChanged(mouseLocation: NSPoint) {
        if dragStartMouse == nil {
            dragStartMouse = mouseLocation
            dragStartOrigin = panel.frame.origin
            didDrag = false
            return
        }
        guard let startMouse = dragStartMouse, let startOrigin = dragStartOrigin else { return }
        let dx = mouseLocation.x - startMouse.x
        let dy = mouseLocation.y - startMouse.y
        if !didDrag && hypot(dx, dy) >= 4 {
            didDrag = true
        }
        if didDrag {
            let candidate = NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy)
            let clamped = Self.clampedOrigin(
                candidate,
                panelSize: panel.frame.size,
                visibleFrames: NSScreen.screens.map(\.visibleFrame))
            panel.setFrameOrigin(clamped)
        }
    }

    private func handleDragEnded(mouseLocation: NSPoint) {
        let wasDragging = didDrag
        dragStartMouse = nil
        dragStartOrigin = nil
        didDrag = false
        if wasDragging {
            // Persist as the compact-panel origin anchored to the nearest horizontal edge
            // so expanding or collapsing quick notes never shifts the chip across sessions.
            let frame = panel.frame
            let visibleFrames = NSScreen.screens.map(\.visibleFrame)
            let compactOrigin = (model.notesExpanded || model.composer != nil)
                ? Self.anchoredOrigin(from: frame, to: compactSize, visibleFrames: visibleFrames)
                : frame.origin
            savedOrigin = compactOrigin
            UserDefaults.standard.set(Double(compactOrigin.x), forKey: Self.savedOriginXKey)
            UserDefaults.standard.set(Double(compactOrigin.y), forKey: Self.savedOriginYKey)
        } else {
            model.onOpen?()
        }
    }

    /// Computes the resized origin keeping the chip pinned to the top-left when on the left half
    /// of its display, or top-right when on the right half, then clamps within visible bounds.
    static func anchoredOrigin(from oldFrame: NSRect, to newSize: NSSize, visibleFrames: [NSRect]) -> NSPoint {
        let center = NSPoint(x: oldFrame.midX, y: oldFrame.midY)
        let targetScreen: NSRect? = visibleFrames.first { $0.contains(center) }
            ?? visibleFrames.min { a, b in
                distanceSquared(from: center, to: a) < distanceSquared(from: center, to: b)
            }
        let anchorLeft = targetScreen.map { oldFrame.midX < $0.midX } ?? false
        let x = anchorLeft ? oldFrame.minX : (oldFrame.maxX - newSize.width)
        let y = oldFrame.maxY - newSize.height
        return clampedOrigin(NSPoint(x: x, y: y), panelSize: newSize, visibleFrames: visibleFrames)
    }

    /// Clamps a floating panel origin onto the nearest connected display's visible frame so
    /// dragging across monitors works freely while preventing off-screen loss on display changes.
    static func clampedOrigin(_ origin: NSPoint, panelSize: NSSize, visibleFrames: [NSRect]) -> NSPoint {
        guard !visibleFrames.isEmpty else { return origin }
        let center = NSPoint(x: origin.x + panelSize.width / 2, y: origin.y + panelSize.height / 2)
        let targetFrame: NSRect = visibleFrames.first { $0.contains(center) }
            ?? visibleFrames.min { a, b in
                distanceSquared(from: center, to: a) < distanceSquared(from: center, to: b)
            }
            ?? visibleFrames[0]
        let maxX = max(targetFrame.minX, targetFrame.maxX - panelSize.width)
        let maxY = max(targetFrame.minY, targetFrame.maxY - panelSize.height)
        return NSPoint(
            x: min(max(origin.x, targetFrame.minX), maxX),
            y: min(max(origin.y, targetFrame.minY), maxY))
    }

    private static func distanceSquared(from point: NSPoint, to rect: NSRect) -> CGFloat {
        let cx = min(max(point.x, rect.minX), rect.maxX)
        let cy = min(max(point.y, rect.minY), rect.maxY)
        let dx = point.x - cx
        let dy = point.y - cy
        return dx * dx + dy * dy
    }
}

final class MeetingHUDPanel: NSPanel {
    var allowsKeyFocus = false
    var onEscapeKey: (() -> Void)?
    override var canBecomeKey: Bool { allowsKeyFocus }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscapeKey?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onEscapeKey?()
            return
        }
        super.keyDown(with: event)
    }
}

final class MeetingHUDModel: ObservableObject {
    struct MarkBadge: Equatable {
        var text: String
        var clock: String
        var token: UUID
    }

    struct Composer: Equatable {
        var momentId: String
        var clock: String
        var hint: String
    }

    @Published var visible = false
    /// `Marked · 14:22` confirmation shown briefly after a bookmark.
    @Published var markBadge: MarkBadge?
    /// Non-nil while the timestamped Quick-Note composer is open.
    @Published var composer: Composer?
    @Published var composerText = ""
    @Published var elapsed = "00:00"
    @Published var dualChannel = true
    @Published var title = ""
    @Published var isPaused = false
    @Published var systemAudioWarning = false
    @Published var notesExpanded = false
    @Published var notes = ""
    var levelProvider: (() -> Float)?
    var onOpen: (() -> Void)?
    var onStop: (() -> Void)?
    var onMinimize: (() -> Void)?
    var onTogglePause: (() -> Void)?
    var onNotesChange: ((String) -> Void)?
    var onBookmark: (() -> Void)?
    var onBookmarkWithNote: (() -> Void)?
    var onComposerSubmit: (() -> Void)?
    var onComposerCancel: (() -> Void)?
    var clockProvider: (() -> String)?
    var onToggleNotesExpanded: (() -> Void)?
    var onCollapseNotes: (() -> Void)?
    var onCompactChipWidthChanged: ((CGFloat) -> Void)?
    var onDragChanged: ((NSPoint) -> Void)?
    var onDragEnded: ((NSPoint) -> Void)?
}

struct MeetingHUDView: View {
    @ObservedObject var model: MeetingHUDModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack(alignment: .top) {
            if model.visible {
                MeetingChip(model: model)
                    .transition(.scale(scale: 0.86, anchor: .top).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.horizontal, 6)
        .padding(.top, 4)
        .padding(.bottom, 12)
        .animation(.spring(response: 0.28, dampingFraction: 0.82), value: model.visible)
    }
}

private struct MeetingChip: View {
    @ObservedObject var model: MeetingHUDModel
    @Environment(\.colorScheme) private var scheme
    @State private var bodyHovering = false
    @State private var pauseHovering = false
    @State private var notesHovering = false
    @State private var bookmarkHovering = false
    @State private var stampHovering = false
    @State private var minimizeHovering = false
    @State private var stopHovering = false
    @FocusState private var notesFocused: Bool
    @FocusState private var composerFocused: Bool

    private var isWide: Bool { model.notesExpanded || model.composer != nil }

    var body: some View {
        let ink = Palette.ink(scheme)
        let shape = RoundedRectangle(cornerRadius: model.notesExpanded ? 12 : 11, style: .continuous)
        let borderAccent: Color = (model.systemAudioWarning || model.isPaused) ? .orange : .red
        let hasNotes = !model.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                DragGrip(ink: ink, highlighted: bodyHovering)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onHover { bodyHovering = $0 }
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in model.onDragChanged?(NSEvent.mouseLocation) }
                            .onEnded { _ in model.onDragEnded?(NSEvent.mouseLocation) }
                    )

                Button {
                    model.onTogglePause?()
                } label: {
                    ZStack {
                        Circle()
                            .fill(
                                model.isPaused
                                    ? Color.orange.opacity(pauseHovering ? 0.28 : 0.18)
                                    : Color.red.opacity(pauseHovering ? 0.28 : 0.18)
                            )
                        Image(systemName: model.isPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(model.isPaused ? Color.orange : Color.red)
                            .offset(x: model.isPaused ? 0.5 : 0)
                    }
                    .frame(width: 20, height: 20)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .onHover { pauseHovering = $0 }
                .help(model.isPaused ? "Resume Meeting Recording" : "Pause Meeting Recording")
                .accessibilityLabel(model.isPaused ? "Resume Meeting Recording" : "Pause Meeting Recording")

                HStack(spacing: 6) {
                    if model.systemAudioWarning {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.orange)
                    }
                    MeetingMiniMeter(
                        levelProvider: model.levelProvider,
                        ink: ink,
                        paused: model.isPaused || !model.visible
                    )
                    if let badge = model.markBadge {
                        HStack(spacing: 3) {
                            Image(systemName: "bookmark.fill")
                                .font(.system(size: 8.5, weight: .semibold))
                            Text("\(badge.text) · \(badge.clock)")
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        }
                        .foregroundStyle(Palette.accent)
                        .transition(.opacity)
                        .accessibilityLabel("\(badge.text) moment at \(badge.clock)")
                    } else {
                        Text(model.elapsed)
                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(ink.opacity(model.isPaused ? 0.62 : 0.9))
                    }
                }
                .animation(.easeOut(duration: 0.18), value: model.markBadge)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .onHover { bodyHovering = $0 }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            model.onDragChanged?(NSEvent.mouseLocation)
                        }
                        .onEnded { _ in
                            model.onDragEnded?(NSEvent.mouseLocation)
                        }
                )
                .help(
                    model.systemAudioWarning
                        ? "Call audio is silent — click to fix permission or drag to move"
                        : (model.isPaused
                            ? "Recording paused · Drag to move, click to open Meeting Note"
                            : (model.title.isEmpty
                                ? "Drag to move · Click to open Meeting Note"
                                : "\(model.title) · Drag to move, click to open"))
                )

                if isWide {
                    Spacer(minLength: 4)
                }

                Rectangle()
                    .fill(ink.opacity(0.14))
                    .frame(width: 0.5, height: 14)

                HStack(spacing: 4.5) {
                    Button {
                        model.onBookmark?()
                    } label: {
                        ZStack {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(
                                    model.markBadge != nil || model.composer != nil
                                        ? Palette.accent.opacity(bookmarkHovering ? 0.28 : 0.18)
                                        : ink.opacity(bookmarkHovering ? 0.16 : 0.08)
                                )
                            Image(systemName: model.markBadge != nil || model.composer != nil ? "bookmark.fill" : "bookmark")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(
                                    model.markBadge != nil || model.composer != nil
                                        ? Palette.accent
                                        : ink.opacity(bookmarkHovering ? 0.92 : 0.72)
                                )
                        }
                        .frame(width: 21, height: 21)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { bookmarkHovering = $0 }
                    .contextMenu {
                        Button("Bookmark + Note…") { model.onBookmarkWithNote?() }
                    }
                    .help("Bookmark this moment · right-click to add a note")
                    .accessibilityLabel("Bookmark this moment")

                    Button {
                        model.onToggleNotesExpanded?()
                    } label: {
                        ZStack(alignment: .topTrailing) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(
                                        model.notesExpanded
                                            ? Palette.accent.opacity(notesHovering ? 0.28 : 0.18)
                                            : ink.opacity(notesHovering ? 0.16 : 0.08)
                                    )
                                Image(systemName: "note.text")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(
                                        model.notesExpanded
                                            ? Palette.accent
                                            : ink.opacity(notesHovering ? 0.92 : 0.72)
                                    )
                            }
                            .frame(width: 21, height: 21)
                            if hasNotes && !model.notesExpanded {
                                Circle()
                                    .fill(Palette.accent)
                                    .frame(width: 4, height: 4)
                                    .offset(x: -1.5, y: 1.5)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { notesHovering = $0 }
                    .help(model.notesExpanded ? "Hide Quick Notes (Esc)" : "Quick Notes Overlay")
                    .accessibilityLabel(model.notesExpanded ? "Hide Quick Notes" : "Open Quick Notes Overlay")

                    Button {
                        model.onMinimize?()
                    } label: {
                        ZStack {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(ink.opacity(minimizeHovering ? 0.16 : 0.08))
                            Image(systemName: "minus")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(ink.opacity(minimizeHovering ? 0.92 : 0.68))
                        }
                        .frame(width: 21, height: 21)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { minimizeHovering = $0 }
                    .help("Minimize to Menu Bar")
                    .accessibilityLabel("Minimize Meeting Indicator to Menu Bar")

                    Button {
                        model.onStop?()
                    } label: {
                        ZStack {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(Color.red.opacity(stopHovering ? 0.30 : 0.16))
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(Color.red)
                                .frame(width: 8, height: 8)
                        }
                        .frame(width: 21, height: 21)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { stopHovering = $0 }
                    .help("Stop Meeting Recording")
                    .accessibilityLabel("Stop Meeting Recording")
                }
            }
            .padding(.leading, 9)
            .padding(.trailing, 6.5)
            .frame(height: 32)

            if let composer = model.composer, !model.notesExpanded {
                Rectangle()
                    .fill(ink.opacity(0.10))
                    .frame(height: 0.5)

                HStack(spacing: 7) {
                    Text(composer.clock)
                        .onOneLine()
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Palette.accent)
                        .padding(.horizontal, 6)
                        .frame(height: 18)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(Palette.accent.opacity(scheme == .dark ? 0.20 : 0.13))
                        )
                        .accessibilityLabel("Note anchored at \(composer.clock)")
                    TextField("Note for \(composer.clock)…", text: $model.composerText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(ink.opacity(0.92))
                        .focused($composerFocused)
                        .onSubmit { model.onComposerSubmit?() }
                        .onKeyPress(.escape) {
                            model.onComposerCancel?()
                            return .handled
                        }
                }
                .padding(.horizontal, 10)
                .frame(height: 34)

                Text("⏎ save · esc keeps the bookmark · \(composer.hint)")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(ink.opacity(0.42))
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 7)
            }

            if model.notesExpanded {
                Rectangle()
                    .fill(ink.opacity(0.10))
                    .frame(height: 0.5)

                ZStack(alignment: .topLeading) {
                    if model.notes.isEmpty {
                        Text("Jot quick notes… (synced to meeting)")
                            .font(.system(size: 12))
                            .foregroundStyle(ink.opacity(0.36))
                            .padding(.top, 9)
                            .padding(.leading, 13)
                            .allowsHitTesting(false)
                    }
                    TextEditor(text: Binding(
                        get: { model.notes },
                        set: { newValue in
                            if model.notes != newValue {
                                model.notes = newValue
                                model.onNotesChange?(newValue)
                            }
                        }
                    ))
                    .font(.system(size: 12))
                    .foregroundStyle(ink.opacity(0.92))
                    .scrollContentBackground(.hidden)
                    .focused($notesFocused)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .onKeyPress(.escape) {
                        model.onCollapseNotes?()
                        return .handled
                    }
                }
                .frame(height: 195)

                Rectangle()
                    .fill(ink.opacity(0.08))
                    .frame(height: 0.5)

                HStack(spacing: 8) {
                    Button {
                        stampCurrentClock()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "plus")
                                .font(.system(size: 8, weight: .bold))
                            Text(model.clockProvider?() ?? model.elapsed)
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        }
                        .foregroundStyle(stampHovering ? Palette.accent : ink.opacity(0.62))
                        .padding(.horizontal, 6)
                        .frame(height: 18)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(stampHovering ? Palette.accent.opacity(0.14) : ink.opacity(0.07))
                        )
                    }
                    .buttonStyle(.plain)
                    .onHover { stampHovering = $0 }
                    .help("Start a new line stamped with the meeting clock")
                    .accessibilityLabel("Insert timestamp")
                    Text(hasNotes ? "Auto-saved · Esc to hide" : "Esc to hide")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(ink.opacity(0.45))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button {
                        model.onOpen?()
                    } label: {
                        HStack(spacing: 3) {
                            Text("Open Meeting")
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 8.5, weight: .semibold))
                        }
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Palette.accent)
                    }
                    .buttonStyle(.plain)
                    .help("Open full Meeting Note window")
                }
                .padding(.horizontal, 10)
                .frame(height: 30)
            }
        }
        .frame(width: isWide ? 312 : nil, alignment: .leading)
        .fixedSize(horizontal: !isWide, vertical: false)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear {
                        if !isWide {
                            model.onCompactChipWidthChanged?(geo.size.width)
                        }
                    }
                    .onChange(of: geo.size.width) { _, newWidth in
                        if !isWide {
                            model.onCompactChipWidthChanged?(newWidth)
                        }
                    }
            }
        )
        .background(Palette.paper(scheme), in: shape)
        .overlay(
            shape.strokeBorder(
                borderAccent.opacity(scheme == .dark ? 0.40 : 0.30),
                lineWidth: 0.75
            )
        )
        .shadow(color: .black.opacity(scheme == .dark ? 0.38 : 0.16), radius: 10, y: 4)
        .onChange(of: model.visible) { _, visible in
            if !visible {
                notesFocused = false
                composerFocused = false
            }
        }
        .onChange(of: model.composer) { _, composer in
            if composer != nil {
                DispatchQueue.main.async {
                    composerFocused = true
                }
            } else {
                composerFocused = false
            }
        }
        .onChange(of: model.notesExpanded) { _, expanded in
            if expanded {
                DispatchQueue.main.async {
                    notesFocused = true
                }
            } else {
                notesFocused = false
            }
        }
    }
}

extension MeetingChip {
    /// Appends a new `- [14:22] ` line to the quick notes so the next thought is anchored to now.
    fileprivate func stampCurrentClock() {
        let clock = model.clockProvider?() ?? model.elapsed
        let updated = MeetingStore.appendingTimestampLine(clock: clock, to: model.notes)
        guard updated != model.notes else { return }
        model.notes = updated
        model.onNotesChange?(updated)
        notesFocused = true
    }
}

private struct DragGrip: View {
    let ink: Color
    let highlighted: Bool

    var body: some View {
        VStack(spacing: 2.2) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 2.2) {
                    Circle().fill(ink.opacity(highlighted ? 0.55 : 0.26)).frame(width: 2, height: 2)
                    Circle().fill(ink.opacity(highlighted ? 0.55 : 0.26)).frame(width: 2, height: 2)
                }
            }
        }
        .padding(.trailing, 1)
    }
}

private struct MeetingMiniMeter: View {
    let levelProvider: (() -> Float)?
    let ink: Color
    var paused: Bool = false
    private let weights: [CGFloat] = [0.45, 0.85, 1.0, 0.75, 0.5]

    var body: some View {
        if paused {
            HStack(spacing: 2) {
                ForEach(0..<weights.count, id: \.self) { _ in
                    Capsule()
                        .fill(Color.orange.opacity(0.45))
                        .frame(width: 2, height: 3)
                }
            }
            .frame(height: 14)
        } else {
            TimelineView(.animation(minimumInterval: 0.08)) { ctx in
                let raw = CGFloat(min(1, max(0, levelProvider?() ?? 0)))
                let t = ctx.date.timeIntervalSinceReferenceDate
                HStack(spacing: 2) {
                    ForEach(0..<weights.count, id: \.self) { i in
                        let wave = 0.65 + 0.35 * CGFloat(sin(t * 7.5 + Double(i) * 1.1))
                        let h = max(3, min(14, 3 + 11 * raw * weights[i] * wave))
                        Capsule()
                            .fill(ink.opacity(raw > 0.03 ? 0.72 : 0.28))
                            .frame(width: 2, height: h)
                    }
                }
                .frame(height: 14)
            }
        }
    }
}
