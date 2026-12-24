import AppKit
import SwiftUI

// MARK: - Navigation Target

enum QuickRecapOpenTarget: Equatable, Sendable {
    case lockedAmbient
    case activeMeeting
    case meeting(id: String, jumpSeconds: Double?)
    case ambient(id: String?, jumpSeconds: Double?)
}

// MARK: - Observable State

final class QuickRecapPanelModel: ObservableObject {
    @Published var window: QuickRecapWindow = .five
    @Published var isLoading: Bool = false
    /// Set while audio that Ambient has not committed yet is being transcribed for this load.
    @Published var isTranscribingLiveAudio: Bool = false
    /// The lines on show are quotes, and a better card is on its way.
    @Published var isImproving: Bool = false
    /// Something was locked or forgotten while this was open, and all it showed went.
    @Published var isBlanked: Bool = false
    @Published var showEngineReason: Bool = false
    @Published var result: QuickRecapResult? = nil
    @Published var showTranscript: Bool = false
    @Published var isPinned: Bool = false
    @Published var copiedFeedback: Bool = false
    @Published var isReadingAloud: Bool = false

    var onSelectWindow: ((QuickRecapWindow) -> Void)?
    var onCopy: (() -> Void)?
    var onToggleReadAloud: (() -> Void)?
    var onOpenInYap: (() -> Void)?
    var onDismiss: (() -> Void)?
    var onTogglePin: (() -> Void)?
    var onToggleTranscript: (() -> Void)?
    /// Opens the moment a line is about.
    var onOpenTurn: ((String) -> Void)?
    var onToggleEngineReason: (() -> Void)?
}

// MARK: - Non-Activating Key-Capable Floating Panel

final class QuickRecapFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - Controller

final class QuickRecapController {
    let model = QuickRecapPanelModel()
    let summarizer: QuickRecapSummarizer

    /// Supplies live inputs and scans recent sessions for the given lookback window.
    /// Called on the main actor; heavy disk I/O should happen inside an async task returned by the closure.
    /// The second argument is called (from any thread) once uncommitted live audio has to be
    /// transcribed first, so the panel can say what it is waiting for, and the third with what
    /// there is without it.
    var collectSnapshot: ((
        QuickRecapWindow, @escaping @Sendable () -> Void, @escaping @Sendable (QuickRecapActivitySnapshot) -> Void
    ) async -> QuickRecapActivitySnapshot)?
    var onSpeak: ((String) -> Void)?
    var onStopSpeaking: (() -> Void)?
    var isSpeaking: (() -> Bool)?
    var onOpenInYap: ((QuickRecapOpenTarget) -> Void)?
    var onOpenTurn: ((QuickRecapTurn) -> Void)?

    private var panel: QuickRecapFloatingPanel?
    private var hostingView: FirstClickHostingView<QuickRecapPanelView>?
    private var clickOutsideMonitor: Any?
    private var localKeyMonitor: Any?
    private var loadTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0
    private var copiedResetWork: DispatchWorkItem?
    private var hasPositionedOnce = false
    /// What is being read aloud is a Catch-Up, and not something else.
    private var isReadingCard = false

    private static let panelWidth: CGFloat = 424

    init(summarizer: QuickRecapSummarizer = QuickRecapSummarizer()) {
        self.summarizer = summarizer
        wireModelCallbacks()
    }

    var isVisible: Bool {
        panel?.isVisible ?? false
    }

    /// How far back a button asked for, while it opens Quick Catch-Up.
    private static var asked: QuickRecapWindow?

    /// Opens Quick Catch-Up on `window` through `toggle`, which is what its hotkey runs: every rule
    /// the hotkey keeps (paused, or mid-dictation) is kept here too.
    static func open(_ window: QuickRecapWindow, through toggle: (() -> Void)?) {
        asked = window
        toggle?()
        asked = nil
    }

    func toggle(defaultWindow: QuickRecapWindow) {
        if let asked = Self.asked {
            show(window: asked)
        } else if isVisible {
            hide()
        } else {
            show(window: defaultWindow)
        }
    }

    func show(window: QuickRecapWindow) {
        model.window = window
        model.showTranscript = false
        model.copiedFeedback = false
        model.isReadingAloud = isSpeaking?() ?? false
        copiedResetWork?.cancel()
        copiedResetWork = nil

        let p = ensurePanel()
        hasPositionedOnce = false
        resizeAndPositionPanel(anchorTop: false)
        p.orderFrontRegardless()
        installEventMonitors()
        load(window: window)
    }

    /// Something was locked or forgotten: nothing made before it stays, on screen or in memory. A
    /// panel that is pinned stays open, and empty; one that is not goes.
    func privacyClosed() {
        summarizer.clearCache()
        loadTask?.cancel()
        loadTask = nil
        loadGeneration &+= 1
        if isReadingCard {
            onStopSpeaking?()
            isReadingCard = false
            model.isReadingAloud = false
        }
        model.isLoading = false
        model.isImproving = false
        model.isTranscribingLiveAudio = false
        model.showTranscript = false
        model.showEngineReason = false
        model.result = nil
        guard isVisible else { return }
        guard model.isPinned else { return hide() }
        model.isBlanked = true
        resizeAndPositionPanel(anchorTop: true)
    }

    func hide() {
        loadTask?.cancel()
        loadTask = nil
        loadGeneration &+= 1
        copiedResetWork?.cancel()
        copiedResetWork = nil
        removeEventMonitors()
        panel?.orderOut(nil)
        model.isLoading = false
        model.isImproving = false
        model.isBlanked = false
        model.showEngineReason = false
        // Nothing that was said waits in a panel nobody sees.
        model.result = nil
        model.isTranscribingLiveAudio = false
        model.copiedFeedback = false
        model.showTranscript = false
        hasPositionedOnce = false
    }

    func refreshSpeakingState(_ speaking: Bool) {
        if !speaking { isReadingCard = false }
        if !speaking || isVisible {
            model.isReadingAloud = speaking
        }
    }

    // MARK: - Private Wiring

    private func wireModelCallbacks() {
        model.onSelectWindow = { [weak self] nextWindow in
            guard let self else { return }
            self.model.window = nextWindow
            self.model.copiedFeedback = false
            self.copiedResetWork?.cancel()
            self.load(window: nextWindow)
        }
        model.onCopy = { [weak self] in
            self?.copySummaryToPasteboard()
        }
        model.onToggleReadAloud = { [weak self] in
            self?.toggleReadAloud()
        }
        model.onOpenInYap = { [weak self] in
            self?.openInYap()
        }
        model.onDismiss = { [weak self] in
            self?.hide()
        }
        model.onTogglePin = { [weak self] in
            guard let self else { return }
            self.model.isPinned.toggle()
        }
        model.onToggleTranscript = { [weak self] in
            guard let self else { return }
            self.model.showTranscript.toggle()
            DispatchQueue.main.async { [weak self] in
                self?.resizeAndPositionPanel(anchorTop: true)
            }
        }
        model.onToggleEngineReason = { [weak self] in
            self?.model.showEngineReason.toggle()
            DispatchQueue.main.async { [weak self] in self?.resizeAndPositionPanel(anchorTop: true) }
        }
        model.onOpenTurn = { [weak self] id in
            guard let self, let turn = self.model.result?.snapshot.turns.first(where: { $0.id == id }) else { return }
            self.onOpenTurn?(turn)
            if !self.model.isPinned { self.hide() }
        }
    }

    private func load(window: QuickRecapWindow) {
        loadTask?.cancel()
        loadGeneration &+= 1
        let generation = loadGeneration
        model.isLoading = true
        model.isImproving = false
        model.isBlanked = false
        model.isTranscribingLiveAudio = false
        model.showEngineReason = false
        model.result = nil
        resizeAndPositionPanel(anchorTop: hasPositionedOnce)

        guard let collectSnapshot else {
            model.isLoading = false
            return
        }

        loadTask = Task { @MainActor [weak self] in
            let snapshot = await collectSnapshot(window, { [weak self] in
                DispatchQueue.main.async {
                    guard let self, self.loadGeneration == generation, self.model.isLoading || self.model.isImproving else { return }
                    self.model.isTranscribingLiveAudio = true
                }
            }, { [weak self] committed in
                // Something to read while the newest audio is recognized.
                let quick = QuickRecapSummarizer.quick(committed)
                DispatchQueue.main.async {
                    guard let self, self.loadGeneration == generation, self.model.isLoading, case .ready = quick.state else { return }
                    self.present(quick, isImproving: true)
                }
            })
            guard let self, !Task.isCancelled, self.loadGeneration == generation else { return }
            self.model.isTranscribingLiveAudio = false

            // Cached, empty, or locked: there is nothing to wait for.
            if !snapshot.turns.isEmpty, self.summarizer.cachedSummary(for: snapshot.cacheKey) == nil {
                self.present(QuickRecapSummarizer.quick(snapshot), isImproving: true)
            }
            let summarized = await self.summarizer.summarize(snapshot, allowCache: true)
            guard !Task.isCancelled, self.loadGeneration == generation else { return }
            self.present(summarized, isImproving: false)
        }
    }

    private func present(_ result: QuickRecapResult, isImproving: Bool) {
        model.result = result
        model.isLoading = false
        model.isImproving = isImproving
        resizeAndPositionPanel(anchorTop: true)
    }

    private func copySummaryToPasteboard() {
        guard let result = model.result, case .ready(let summary) = result.state else { return }
        let markdown = summary.markdownForCopy(snapshot: result.snapshot)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(markdown, forType: .string)

        model.copiedFeedback = true
        copiedResetWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.model.copiedFeedback = false
            self?.copiedResetWork = nil
        }
        copiedResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
    }

    private func toggleReadAloud() {
        if isSpeaking?() == true {
            onStopSpeaking?()
            model.isReadingAloud = false
            return
        }
        guard let result = model.result, case .ready(let summary) = result.state else { return }
        let speech = summary.plainTextForSpeech
        guard !speech.isEmpty else { return }
        model.isReadingAloud = true
        onSpeak?(speech)
        isReadingCard = true
    }

    private func openInYap() {
        guard let result = model.result else {
            onOpenInYap?(.ambient(id: nil, jumpSeconds: nil))
            hide()
            return
        }
        let target: QuickRecapOpenTarget
        switch result.state {
        case .locked:
            target = .lockedAmbient
        case .empty(_, let meetingRecording):
            target = meetingRecording ? .activeMeeting : .ambient(id: nil, jumpSeconds: nil)
        case .ready:
            let snap = result.snapshot
            if snap.sourceKind == .activeMeeting || (snap.meetingIsRecording && !snap.primarySessionIsAmbient) {
                target = .activeMeeting
            } else if let sid = snap.primarySessionId, !snap.primarySessionIsAmbient {
                target = .meeting(id: sid, jumpSeconds: snap.primarySessionJumpSeconds)
            } else {
                target = .ambient(id: snap.primarySessionId, jumpSeconds: snap.primarySessionJumpSeconds)
            }
        }
        onOpenInYap?(target)
        hide()
    }

    // MARK: - Panel Lifecycle & Positioning

    func ensurePanel() -> QuickRecapFloatingPanel {
        if let existing = panel { return existing }
        let host = FirstClickHostingView(rootView: QuickRecapPanelView(model: model))
        let p = QuickRecapFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 220),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        // Moved by the `WindowDragArea` in the view.
        p.isMovable = true
        // What somebody missed is theirs to know: a shared screen or a recording does not show it.
        p.sharingType = .none
        p.contentView = host
        FloatingOverlaySpaces.shared.adopt(p, as: .card)
        self.hostingView = host
        self.panel = p
        return p
    }

    private func resizeAndPositionPanel(anchorTop: Bool) {
        guard let panel, let host = hostingView else { return }
        host.layoutSubtreeIfNeeded()
        // Opened again, it comes to the display in use, not the one it was last on.
        let screen = (hasPositionedOnce ? panel.screen : nil) ?? FloatingOverlaySpaces.activeScreen()
        guard let visible = screen?.visibleFrame else { return }

        let maxHeight = max(240, visible.height - 64)
        let fitting = host.fittingSize
        let width = Self.panelWidth
        let height = min(max(132, ceil(fitting.height)), maxHeight)

        let targetFrame: NSRect
        if anchorTop && hasPositionedOnce {
            let current = panel.frame
            let topY = min(visible.maxY - 14, max(current.maxY, visible.minY + height + 14))
            var x = current.minX
            x = min(max(x, visible.minX + 12), visible.maxX - width - 12)
            let y = max(visible.minY + 14, topY - height)
            targetFrame = NSRect(x: round(x), y: round(y), width: width, height: height)
        } else {
            // Position near top-center / slightly upper-center on the active screen.
            let x = visible.midX - width / 2
            let topY = visible.maxY - 56
            let y = max(visible.minY + 18, topY - height)
            targetFrame = NSRect(x: round(x), y: round(y), width: width, height: height)
            hasPositionedOnce = true
        }
        panel.setFrame(targetFrame, display: true)
    }

    private func installEventMonitors() {
        removeEventMonitors()
        clickOutsideMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let panel = self.panel, panel.isVisible, !self.model.isPinned else { return }
                let loc = NSEvent.mouseLocation
                if !panel.frame.contains(loc) {
                    self.hide()
                }
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Escape
                self?.hide()
                return nil
            }
            return event
        }
    }

    private func removeEventMonitors() {
        if let m = clickOutsideMonitor {
            NSEvent.removeMonitor(m)
            clickOutsideMonitor = nil
        }
        if let m = localKeyMonitor {
            NSEvent.removeMonitor(m)
            localKeyMonitor = nil
        }
    }
}

// MARK: - SwiftUI Floating Card View

struct QuickRecapPanelView: View {
    @ObservedObject var model: QuickRecapPanelModel
    @Environment(\.colorScheme) private var scheme

    private static let turnTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    private var subtitleText: String {
        if model.isLoading {
            return "Last \(model.window.longLabel)"
        }
        return model.result?.snapshot.subtitle ?? "Last \(model.window.longLabel)"
    }

    var body: some View {
        let cardShape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            headerSection
            Divider().opacity(0.45).allowsHitTesting(false)
            bodySection
            if let result = model.result, case .ready = result.state {
                Divider().opacity(0.45).allowsHitTesting(false)
                footerSection
            }
        }
        .frame(width: 424, alignment: .leading)
        .background {
            ZStack {
                QuickRecapMaterialBackground()
                Surface.windowTint(scheme).opacity(scheme == .dark ? 0.52 : 0.45)
                // The header and every gap between the controls move the panel.
                WindowDragArea()
            }
            .clipShape(cardShape)
        }
        .overlay(
            cardShape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.75)
                .allowsHitTesting(false)
        )
        .clipShape(cardShape)
    }

    // MARK: Header

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 10) {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Palette.accent.opacity(scheme == .dark ? 0.20 : 0.14))
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Palette.accent)
                }
                .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 1.5) {
                    Text("Catch-Up")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(subtitleText)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .allowsHitTesting(false)

            Spacer(minLength: 6)

            windowSwitcher

            HStack(spacing: 4) {
                Button {
                    model.onTogglePin?()
                } label: {
                    Image(systemName: model.isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(model.isPinned ? Palette.accent : .secondary)
                        .frame(width: 24, height: 24)
                        .background(
                            (model.isPinned ? Palette.accent.opacity(0.15) : Surface.wash(scheme)),
                            in: Circle()
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(model.isPinned ? "Unpin panel (dismiss on click outside)" : "Pin panel open")
                .accessibilityLabel(model.isPinned ? "Unpin Catch-Up panel" : "Pin Catch-Up panel")

                Button {
                    model.onDismiss?()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(Surface.wash(scheme), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Close (Esc)")
                .accessibilityLabel("Close Catch-Up")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var windowSwitcher: some View {
        HStack(spacing: 2) {
            ForEach(QuickRecapWindow.allCases) { option in
                let selected = model.window == option
                Button {
                    guard model.window != option else { return }
                    model.onSelectWindow?(option)
                } label: {
                    Text(option.shortLabel)
                        .onOneLine()
                        .font(.system(size: 11, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? (scheme == .dark ? .white : .primary) : .secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(selected ? Surface.control(scheme, hovering: true) : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Last \(option.longLabel)")
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Surface.stage(scheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Surface.faintHairline(scheme), lineWidth: 0.5)
        )
    }

    // MARK: Body

    @ViewBuilder
    private var bodySection: some View {
        if model.isLoading {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(
                    model.isTranscribingLiveAudio
                        ? "Catching up on live audio…"
                        : "Summarizing the last \(model.window.longLabel)…"
                )
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 22)
            .allowsHitTesting(false)
        } else if model.isBlanked {
            blankedBody
        } else if let result = model.result {
            switch result.state {
            case .locked(let count):
                lockedBody(lockedCount: count)
            case .empty(let ambientEnabled, let meetingRecording):
                emptyBody(ambientEnabled: ambientEnabled, meetingRecording: meetingRecording)
            case .ready(let summary):
                readyBody(snapshot: result.snapshot, summary: summary)
            }
        } else {
            emptyBody(ambientEnabled: false, meetingRecording: false)
        }
    }

    private func lockedBody(lockedCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Palette.accent)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 3) {
                    Text("Ambient Vault is locked")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(
                        lockedCount == 1
                            ? "1 recent Ambient moment is encrypted with your Secure Enclave. Unlock with Touch ID in Yap to read it."
                            : "\(lockedCount) recent Ambient moments are encrypted with your Secure Enclave. Unlock with Touch ID in Yap to read them."
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .allowsHitTesting(false)

            HStack {
                Spacer()
                Button {
                    model.onOpenInYap?()
                } label: {
                    Label("Open & Unlock in Yap", systemImage: "touchid")
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Palette.accent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .foregroundStyle(Color.white)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
    }

    private func emptyBody(ambientEnabled: Bool, meetingRecording: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "waveform.slash")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 3) {
                    Text("Nothing heard in the last \(model.window.longLabel)")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)

                    if !ambientEnabled && !meetingRecording {
                        Text("Ambient mode and meeting recording are both off. Turn on Ambient or start a meeting to capture live context.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("No speech was transcribed in this window yet.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .allowsHitTesting(false)

            let widerWindows = QuickRecapWindow.allCases.filter { $0.rawValue > model.window.rawValue }
            if !widerWindows.isEmpty {
                HStack(spacing: 6) {
                    Text("Look back further:")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                    ForEach(widerWindows) { wider in
                        Button("Try \(wider.shortLabel)") {
                            model.onSelectWindow?(wider)
                        }
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Surface.control(scheme), in: Capsule())
                        .overlay(Capsule().strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
                        .buttonStyle(.plain)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(16)
    }

    private var blankedBody: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock.fill").font(.system(size: 14)).foregroundStyle(.secondary).padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text("Cleared").font(.system(size: 13, weight: .semibold))
                Text("Something was locked or forgotten, so this Catch-Up is gone. Pick a window to make a new one.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    private func itemRow(_ item: YapCatchUpItem, digest: YapCatchUpDigest) -> some View {
        let index = digest.speakers.firstIndex { $0.speaker.id == item.speaker.id } ?? 0
        let color = item.speaker.kind == .unidentified
            ? Color.secondary
            : MeetingSpeakerPalette.color(forLabel: item.speaker.name, fallbackIndex: index, isYou: item.speaker.kind == .you, profiles: [])
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            (Text(item.speaker.displayName).fontWeight(.semibold).foregroundColor(MeetingSpeakerPalette.textColor(color, scheme: scheme))
                + Text(item.continuesName ? " \(item.text)" : "  \(item.text)"))
                .font(.system(size: 12.5))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .help(item.isVerbatim ? "" : "“\(item.quote)”")
            Spacer(minLength: 4)
            Button { model.onOpenTurn?(item.turnID) } label: {
                Text(item.agoLabel(now: Date(timeIntervalSince1970: digest.generatedAt)))
                    .onOneLine()
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Surface.wash(scheme), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("Go to this moment")
            .accessibilityLabel("Go to this moment, \(item.agoLabel(now: Date(timeIntervalSince1970: digest.generatedAt)))")
        }
    }

    private func cardBody(_ digest: YapCatchUpDigest) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            if digest.card.isThin {
                Text("Not much was said in the last \(model.window.longLabel).")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
            // What is asked of the reader comes before everything else.
            ForEach(digest.card.sections.filter { $0.section == .forYou }, id: \.section) { section($0.section, $0.items, digest) }
            if !digest.card.gist.isEmpty {
                Text(digest.card.gist)
                    .font(.system(size: 13, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            ForEach(digest.card.sections.filter { $0.section != .forYou }, id: \.section) { section($0.section, $0.items, digest) }
        }
    }

    private func section(_ kind: YapCatchUpCard.Section, _ items: [YapCatchUpItem], _ digest: YapCatchUpDigest) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !digest.card.isThin {
                Label(kind.title, systemImage: kind.symbolName)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(kind == .forYou ? Palette.accent : .secondary)
            }
            ForEach(items) { itemRow($0, digest: digest) }
        }
        .padding(kind == .forYou ? 9 : 0)
        .background {
            if kind == .forYou {
                RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Palette.accent.opacity(scheme == .dark ? 0.14 : 0.08))
            }
        }
    }

    /// Who wrote it, or that somebody is still writing.
    private func provenance(_ digest: YapCatchUpDigest, snapshot: QuickRecapActivitySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if model.isImproving {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(model.isTranscribingLiveAudio ? "Catching up on the newest audio…" : "Writing a summary…")
                }
                .allowsHitTesting(false)
            } else {
                HStack(spacing: 6) {
                    Button { model.onToggleEngineReason?() } label: {
                        HStack(spacing: 5) {
                            Image(systemName: engineSymbol(digest)).font(.system(size: 9.5))
                            Text(digest.engineLabel(on: "this Mac")).onOneLine()
                            if digest.engineExplanation != nil { Image(systemName: "info.circle").font(.system(size: 9)) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .allowsHitTesting(digest.engineExplanation != nil)
                    .help(digest.engineExplanation ?? "")
                    if snapshot.hasLockedAmbientSessions {
                        Text("·")
                        Image(systemName: "lock.fill").font(.system(size: 9))
                        Text("Locked Ambient excluded")
                    }
                    Spacer(minLength: 0)
                }
                if model.showEngineReason, let reason = digest.engineExplanation {
                    Text(reason).fixedSize(horizontal: false, vertical: true)
                }
            }
            ForEach(digest.coverageLines, id: \.self) { line in
                Text(line).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.system(size: 10.5))
        .foregroundStyle(.secondary)
    }

    /// The symbol for Apple Intelligence came with macOS 15.1.
    private func engineSymbol(_ digest: YapCatchUpDigest) -> String {
        NSImage(systemSymbolName: digest.engineSymbolName, accessibilityDescription: nil) == nil ? "sparkles" : digest.engineSymbolName
    }

    private func readyBody(snapshot: QuickRecapActivitySnapshot, summary: QuickRecapSummary) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            if !summary.digest.card.isEmpty {
                // Fifteen busy minutes can be more than a small screen has room for.
                ViewThatFits(in: .vertical) {
                    cardBody(summary.digest)
                    ScrollView { cardBody(summary.digest) }
                }
                .frame(maxHeight: 420)
                .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(summary.mediaBullets, id: \.self) { line in
                Label(line, systemImage: "photo")
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            provenance(summary.digest, snapshot: snapshot)

            // Collapsible recent transcript
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    model.onToggleTranscript?()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: model.showTranscript ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .frame(width: 10)
                        Text("Recent transcript (\(snapshot.turns.count))")
                            .font(.system(size: 11.5, weight: .medium))
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if model.showTranscript {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(snapshot.turns) { turn in
                                HStack(alignment: .firstTextBaseline, spacing: 7) {
                                    Text(Self.turnTimeFormatter.string(from: turn.timestamp))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                        .frame(width: 52, alignment: .leading)
                                    Text("\(turn.isSyncedMedia ? turn.speakerLabel : turn.speaker.displayName):")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                    Text(turn.text)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.primary.opacity(0.9))
                                        .fixedSize(horizontal: false, vertical: true)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                        .padding(8)
                    }
                    .frame(maxHeight: 176)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Surface.stage(scheme))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Surface.faintHairline(scheme), lineWidth: 0.5)
                    )
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }

    // MARK: Footer

    private var footerSection: some View {
        HStack(spacing: 8) {
            Button {
                model.onCopy?()
            } label: {
                Label(
                    model.copiedFeedback ? "Copied" : "Copy",
                    systemImage: model.copiedFeedback ? "checkmark" : "doc.on.doc"
                )
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(model.copiedFeedback ? Color.green : .primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Surface.control(scheme), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
                )
            }
            .buttonStyle(.plain)

            Button {
                model.onToggleReadAloud?()
            } label: {
                Label(
                    model.isReadingAloud ? "Stop" : "Read Aloud",
                    systemImage: model.isReadingAloud ? "stop.fill" : "speaker.wave.2"
                )
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(model.isReadingAloud ? Palette.accent : .primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Surface.control(scheme), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(
                            model.isReadingAloud ? Palette.accent.opacity(0.45) : Surface.hairline(scheme),
                            lineWidth: 0.5
                        )
                )
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)

            Button {
                model.onOpenInYap?()
            } label: {
                Label("Open in Yap", systemImage: "arrow.up.right")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Palette.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Palette.accent.opacity(scheme == .dark ? 0.16 : 0.11), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

private struct QuickRecapMaterialBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
