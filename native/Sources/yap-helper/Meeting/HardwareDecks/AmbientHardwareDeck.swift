import AppKit
import SwiftUI

// MARK: - What an Ambient deck shows

/// One line on a deck's screen: who spoke and what they said.
struct DeckTranscriptLine: Identifiable, Equatable {
    let id: String
    let name: String
    let color: Color
    let text: String
}

/// Everything an Ambient deck draws, worked out by the timeline from what it already holds.
/// While the Ambient Vault withholds a moment, nothing of what was said is in here.
struct AmbientDeckContent: Equatable {
    enum Status: Equatable {
        case off
        case listening
        case capturing
        case muted
        case meeting
        case paused
    }

    var status: Status = .off
    /// When Ambient began listening without a break, for the clock and the platter.
    var listeningSince: Date?
    /// True while the vault withholds what is being said: the deck shows a lock, not words.
    var vaultLocked = false
    /// The last few turns of the conversation being heard, oldest first. Empty when locked.
    var lines: [DeckTranscriptLine] = []
    var voices = 0
    var words = 0
    /// When this Mac's microphone heard speech today.
    var micSpans: [ClosedRange<Date>] = []
    /// When the paired iPhone sent something today: a photo, or a sync.
    var phoneTimes: [Date] = []
    /// The paired iPhone's name, when one is paired.
    var phoneName: String?
    var marksToday = 0
    var isRecordingMeeting = false
    var meetingShortcut: String?
    var catchUpShortcut: String?
    /// A fixed clock for an off-screen render. Nil in the running app.
    var previewNow: Date?

    var isLive: Bool { status == .listening || status == .capturing }

    var statusLabel: String {
        switch status {
        case .off: return "Off"
        case .listening: return "Listening"
        case .capturing: return "Capturing"
        case .muted: return "Muted"
        case .meeting: return "In meeting"
        case .paused: return "Paused"
        }
    }

    /// `3 voices · 612 words`, or nil when there is nothing to count or the vault withholds it.
    var stats: String? {
        guard !vaultLocked, words > 0 else { return nil }
        return "\(voices) \(voices == 1 ? "voice" : "voices") · \(words) \(words == 1 ? "word" : "words")"
    }

    /// `42:18`, or dashes when Ambient is not listening.
    func clock(at now: Date) -> String {
        listeningSince == nil ? "--:--" : DeckClock.elapsed(elapsed(at: now))
    }

    /// What VoiceOver reads for the readout: everything the drawing of it says.
    func spoken(at now: Date) -> String {
        var parts: [String] = []
        if listeningSince != nil { parts.append("\(clock(at: now)) elapsed") }
        if vaultLocked { parts.append("locked in the Ambient Vault") }
        if let stats { parts.append(stats.replacingOccurrences(of: " · ", with: ", ")) }
        if let phoneName {
            let last = phoneTimes.max().map { ", last synced at \(AmbientFormat.time.string(from: $0))" } ?? ""
            parts.append("\(phoneName) paired\(last)")
        }
        return parts.joined(separator: ", ")
    }

    func elapsed(at now: Date) -> Double {
        guard let listeningSince else { return 0 }
        return max(0, now.timeIntervalSince(listeningSince))
    }

    static func status(for snapshot: AmbientRecordingController.Snapshot) -> Status {
        guard snapshot.isEnabled else { return .off }
        switch snapshot.phase {
        case .off: return .off
        case .capturingEpisode: return .capturing
        case .idleListening, .finalizing: return .listening
        case .privacyMuted: return .muted
        case .pausedForManualMeeting: return .meeting
        case .pausedClamshell, .pausedGhostNearby, .sleeping: return .paused
        }
    }
}

/// What a deck's keys do. Every one reaches a real controller.
struct AmbientDeckActions {
    /// Opens the Quick Capture panel.
    var snap: () -> Void = {}
    /// Grabs a region of the screen and attaches it.
    var grabScreen: () -> Void = {}
    /// Opens the file picker.
    var chooseFiles: () -> Void = {}
    /// Attaches dropped files.
    var attach: ([URL]) -> Void = { _ in }
    /// Saves what Ambient just heard.
    var mark: () -> Void = {}
    /// Starts a meeting, or opens the one being recorded.
    var meeting: () -> Void = {}
    /// Opens Quick Catch-Up.
    var catchUp: () -> Void = {}
    /// Mutes or resumes listening.
    var toggleMute: () -> Void = {}
    var earlierDay: (() -> Void)?
    var laterDay: (() -> Void)?
    /// Opens the moment one newer (`-1`) or one older (`+1`) than the one that is open.
    var stepMoment: (Int) -> Void = { _ in }
    /// The live mic picker. Without one there is no button for it.
    var mics: LiveMicPickerModel? = nil
}

extension AmbientDeckContent {
    // The keys every Ambient deck shares, named the same on all of them.

    func snapKey(_ actions: AmbientDeckActions) -> DeckKey {
        DeckKey(
            label: "Snap", spoken: "Snap a photo or clip", symbol: "camera", help: "Open Quick Capture (⌥⌘C)",
            action: actions.snap)
    }

    func regionKey(_ actions: AmbientDeckActions) -> DeckKey {
        DeckKey(
            label: "Region", spoken: "Capture a region of the screen", symbol: "rectangle.dashed",
            help: "Capture a region of the screen", action: actions.grabScreen)
    }

    func attachKey(_ actions: AmbientDeckActions) -> DeckKey {
        DeckKey(
            label: "Attach", spoken: "Attach files", symbol: "paperclip",
            help: "Attach files, or drop them on the deck", action: actions.chooseFiles)
    }

    func markKey(_ actions: AmbientDeckActions) -> DeckKey {
        DeckKey(
            label: "Mark", spoken: marksToday == 0 ? "Mark" : "Mark, \(marksToday) today", symbol: "bookmark",
            help: "Save what was just heard and keep its audio", enabled: isLive, count: marksToday,
            action: actions.mark)
    }

    func catchUpKey(_ actions: AmbientDeckActions) -> DeckKey {
        DeckKey(
            label: "Catch Up", spoken: "Quick Catch-Up", symbol: "list.bullet",
            help: "What was said in the last few minutes" + (catchUpShortcut.map { " (\($0))" } ?? ""),
            action: actions.catchUp)
    }

    func meetingKey(_ actions: AmbientDeckActions) -> DeckKey {
        DeckKey(
            label: "Meeting", spoken: isRecordingMeeting ? "Open the meeting being recorded" : "Start recording a meeting",
            symbol: "record.circle",
            help: isRecordingMeeting
                ? "Open the meeting being recorded"
                : "Start recording a meeting" + (meetingShortcut.map { " (\($0))" } ?? ""),
            lit: isRecordingMeeting, action: actions.meeting)
    }

    func muteKey(_ actions: AmbientDeckActions) -> DeckKey {
        let muted = status == .muted
        return DeckKey(
            label: muted ? "Muted" : "Mute", spoken: muted ? "Resume listening" : "Mute Ambient",
            symbol: muted ? "mic.slash.fill" : "mic", help: muted ? "Resume listening" : "Mute Ambient",
            lit: muted, enabled: status != .off, action: actions.toggleMute)
    }
}

/// Fixed state for an off-screen render of a deck (`AmbientTimelinePreview.deck`).
struct AmbientDeckPreview {
    var now: Date
    var listeningSince: Date?
    /// Microphone levels, oldest first.
    var levels: [Float] = []
    var phoneName: String? = nil
    var phoneTimes: [Date] = []
    /// Draws the deck as it looks with files dragged over it.
    var isDropTargeted = false
    /// The style to draw, whatever is kept in `UserDefaults`.
    var style: HardwareDeckStyle? = nil
}

// MARK: - Session clock

/// How long Ambient has been listening without a break. Starts when listening starts, and
/// stops the moment it is muted, paused or switched off.
final class AmbientDeckSessionClock: ObservableObject {
    @Published private(set) var listeningSince: Date?

    /// When the unbroken stretch of listening began, given what it was and what Ambient is now.
    static func next(
        current: Date?, snapshot: AmbientRecordingController.Snapshot, now: Date
    ) -> Date? {
        guard snapshot.isActivelyListening else { return nil }
        return current ?? now
    }

    func update(_ snapshot: AmbientRecordingController.Snapshot, now: Date = Date()) {
        let next = Self.next(current: listeningSince, snapshot: snapshot, now: now)
        if next != listeningSince { listeningSince = next }
    }

    /// A fixed start for an off-screen render.
    func applyPreview(_ start: Date?) {
        if listeningSince != start { listeningSince = start }
    }
}

// MARK: - Live level feed

/// Samples a live level ten times a second while a deck is on screen, and keeps the last few
/// seconds of it for a waveform. It holds numbers, never audio, and stops the moment the deck
/// is hidden so an idle window costs nothing.
final class DeckLevelFeed: ObservableObject {
    static let interval: TimeInterval = 0.1

    @Published private(set) var history = DeckLevelHistory(capacity: 240)
    @Published private(set) var level: Float = 0
    private var timer: Timer?
    private var provider: (() -> Float)?

    var isRunning: Bool { timer != nil }

    func start(_ provider: @escaping () -> Float) {
        self.provider = provider
        guard timer == nil else { return }
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in self?.tick() }
        timer.tolerance = 0.02
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        provider = nil
        if level != 0 { level = 0 }
    }

    private func tick() {
        let next = min(1, max(0, provider?() ?? 0))
        history.push(next)
        if abs(next - level) > 0.004 || (next == 0 && level != 0) { level = next }
    }

    /// Fixed levels for an off-screen render, oldest first.
    func applyPreview(_ levels: [Float]) {
        stop()
        var next = DeckLevelHistory(capacity: 240)
        for value in levels { next.push(value) }
        history = next
        level = levels.last ?? 0
    }

    deinit { timer?.invalidate() }
}

/// Text that follows the clock: redrawn once a second while live, still otherwise.
struct DeckTicking<Content: View>: View {
    /// A fixed time for an off-screen render.
    var previewNow: Date?
    var live = true
    var every: TimeInterval = 1
    @ViewBuilder var content: (Date) -> Content

    var body: some View {
        if let previewNow {
            content(previewNow)
        } else if live {
            TabVisibilityReader { active, onScreen in
                TimelineView(.periodic(from: .now, by: every)) { context in
                    content(context.date)
                }
                // Hidden: the timeline stops asking for frames.
                .id(active && onScreen)
            }
        } else {
            content(Date())
        }
    }
}

// MARK: - Layout

/// How a deck is drawn in the room it has: at a scale, or folded down to a rail.
enum DeckLayout: Equatable {
    case full(scale: CGFloat)
    case rail

    static let railWidth: CGFloat = 54

    /// A deck designed at `design` in a pane of `available`, leaving `reserve` points beside it
    /// for what it sits next to. Below `minimumScale` its lettering stops being legible, so it
    /// folds to a rail instead; it never grows past its design size.
    static func resolve(
        design: CGSize, available: CGSize, reserve: CGFloat = 400, minimumScale: CGFloat = 0.62,
        collapsed: Bool = false
    ) -> DeckLayout {
        guard !collapsed, design.width > 0, design.height > 0 else { return .rail }
        let byHeight = available.height / design.height
        let byWidth = (available.width - reserve) / design.width
        let scale = min(1, byHeight, byWidth)
        return scale >= minimumScale ? .full(scale: scale) : .rail
    }

    var width: CGFloat {
        switch self {
        case .full: return 0
        case .rail: return Self.railWidth
        }
    }
}

extension HardwareDeckStyle {
    /// The size the Ambient deck of this style is designed at.
    var ambientDesignSize: CGSize {
        switch self {
        case .monolith: return CGSize(width: 420, height: 664)
        case .teComposer: return CGSize(width: 384, height: 672)
        case .alabaster: return CGSize(width: 356, height: 664)
        }
    }

    /// The size the live-meeting deck of this style is designed at.
    var meetingDesignSize: CGSize { CGSize(width: 330, height: 644) }

    /// The size the playback inspector of this style is designed at.
    var playbackDesignSize: CGSize { CGSize(width: 412, height: 664) }
}

/// Resizes the window a deck is in so the whole deck fits, when it is too small for it.
enum DeckWindow {
    /// The content size a window needs for a deck designed at `design` beside `reserve` points
    /// of content, under `chrome` points of title bar.
    static func sizeFitting(design: CGSize, reserve: CGFloat = 460, chrome: CGFloat = 44) -> CGSize {
        CGSize(width: design.width + reserve, height: design.height + chrome)
    }

    static func grow(toFit design: CGSize) {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow, let screen = window.screen else { return }
        let wanted = sizeFitting(design: design)
        let visible = screen.visibleFrame
        var frame = window.frame
        let chromeHeight = frame.height - window.contentLayoutRect.height
        let width = min(visible.width, max(frame.width, wanted.width))
        let height = min(visible.height, max(frame.height, wanted.height + max(0, chromeHeight - 44)))
        guard width > frame.width + 1 || height > frame.height + 1 else { return }
        // Grow from the top-left corner, kept on the screen.
        frame.origin.y -= height - frame.height
        frame.size = CGSize(width: width, height: height)
        frame.origin.x = min(max(visible.minX, frame.origin.x), visible.maxX - width)
        frame.origin.y = min(max(visible.minY, frame.origin.y), visible.maxY - height)
        window.setFrame(frame, display: true, animate: true)
    }
}

// MARK: - The deck column beside the timeline

/// The hardware deck beside the Ambient timeline, in the style chosen in Settings. Files dropped
/// anywhere on it are attached. In a window too small for it, it folds down to a rail of keys.
struct AmbientHardwareDeckColumn: View {
    let content: AmbientDeckContent
    let actions: AmbientDeckActions
    let layout: DeckLayout
    let style: HardwareDeckStyle
    @ObservedObject var feed: DeckLevelFeed
    var forceDropTargeted = false
    let onCollapse: () -> Void
    let onExpand: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var dropTargeted = false

    private var deck: DeckTheme { DeckTheme.resolve(style, scheme: scheme) }
    private var targeted: Bool { dropTargeted || forceDropTargeted }

    var body: some View {
        Group {
            switch layout {
            case .full(let scale):
                let design = style.ambientDesignSize
                DeckScaledColumn(design: design, scale: scale) { height in
                    full(height: height)
                }
            case .rail:
                AmbientDeckRail(deck: deck, content: content, actions: actions, feed: feed, onExpand: onExpand)
                    .frame(width: DeckLayout.railWidth)
            }
        }
        .overlay {
            if targeted, case .full = layout {
                DeckDropHighlight(label: "Drop to attach", radius: 0).padding(6)
            }
        }
        .onDrop(of: AttachmentDrop.types, isTargeted: $dropTargeted) { providers in
            AttachmentDrop.handle(providers, attach: actions.attach)
        }
        .contextMenu {
            ForEach(HardwareDeckStyle.allCases) { option in
                Button {
                    HardwareDeckStyle.store(option)
                } label: {
                    if option == style { Label(option.title, systemImage: "checkmark") } else { Text(option.title) }
                }
            }
            Divider()
            if case .full = layout {
                Button("Fold Deck to a Rail", action: onCollapse)
            } else {
                Button("Open Deck", action: onExpand)
            }
        }
        .animation(.easeOut(duration: 0.15), value: targeted)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(style.title) deck")
    }

    @ViewBuilder
    private func full(height: CGFloat) -> some View {
        switch style {
        case .monolith:
            MonolithAmbientDeck(deck: deck, content: content, actions: actions, feed: feed)
        case .teComposer:
            TEComposerAmbientDeck(deck: deck, content: content, actions: actions, feed: feed, dropTargeted: targeted)
        case .alabaster:
            AlabasterAmbientDeck(deck: deck, content: content, actions: actions, feed: feed)
        }
    }
}

/// A deck drawn at its design width and at least its design height, then scaled as one piece.
struct DeckScaledColumn<Content: View>: View {
    let design: CGSize
    let scale: CGFloat
    @ViewBuilder var content: (_ height: CGFloat) -> Content

    var body: some View {
        GeometryReader { geo in
            let height = max(design.height, geo.size.height / max(0.01, scale))
            content(height)
                .frame(width: design.width, height: height)
                .scaleEffect(scale, anchor: .topLeading)
                .frame(width: design.width * scale, height: geo.size.height, alignment: .topLeading)
                .clipped()
        }
        .frame(width: design.width * scale)
    }
}

/// The deck folded down: a strip of its keys, for a window too small for the whole thing.
struct AmbientDeckRail: View {
    let deck: DeckTheme
    let content: AmbientDeckContent
    let actions: AmbientDeckActions
    let feed: DeckLevelFeed
    let onExpand: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            DeckExpandButton(deck: deck, action: onExpand)
            DeckTicking(previewNow: content.previewNow, live: content.isLive) { now in
                VStack(spacing: 4) {
                    DeckStatusLight(deck: deck, input: content.ledInput, size: 5, previewNow: content.previewNow)
                    Text(content.clock(at: now))
                        .font(.deckMono(9))
                        .foregroundStyle(deck.engrave)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Ambient \(content.statusLabel)")
                .accessibilityValue(content.spoken(at: now))
            }
            .padding(.bottom, 2)
            if let mics = actions.mics {
                DeckMicButton(
                    deck: deck, picker: mics, feed: feed, live: content.isLive, muted: content.status == .muted, look: .rail)
            }
            DeckRailKey(deck: deck, key: content.snapKey(actions))
            DeckRailKey(deck: deck, key: content.regionKey(actions))
            DeckRailKey(deck: deck, key: content.attachKey(actions))
            DeckRailKey(deck: deck, key: content.markKey(actions))
            DeckRailKey(deck: deck, key: content.catchUpKey(actions))
            DeckRailKey(deck: deck, key: content.meetingKey(actions))
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(deck.chassis)
    }
}

// MARK: - Pieces shared by the decks

/// One line on a deck's black glass: who spoke, and what they said. The newest keeps its end in
/// view, with a caret while more may come.
struct DeckScreenLine: View {
    let line: DeckTranscriptLine
    /// A fixed column for the name, so stacked lines align. Nil sets it to the name.
    var nameWidth: CGFloat? = nil
    var newest = true
    var live = true

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(line.name)
                .font(.deckUI(11, .semibold))
                .foregroundStyle(line.color)
                .lineLimit(1)
                .frame(width: nameWidth, alignment: .leading)
                .frame(maxWidth: nameWidth ?? 76, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
            Text(line.text)
                .font(.deckUI(12))
                .foregroundStyle(DeckLamp.screenInk)
                .lineLimit(1)
                .truncationMode(newest ? .head : .tail)
            if newest, live {
                Capsule().fill(DeckLamp.orange).frame(width: 2, height: 12)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 2 }
                    .padding(.leading, -5)
                    .accessibilityHidden(true)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

/// With the vault locked, a deck's screen shows this and never a word.
struct DeckVaultLockLine: View {
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "lock.fill").font(.system(size: 10, weight: .medium))
            Text("Vault locked").font(.deckUI(12)).lineLimit(1)
        }
        .foregroundStyle(DeckLamp.screenInk.opacity(0.62))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Locked in the Ambient Vault")
    }
}

/// The trace of the microphone on a deck's screen: live levels, or a flat line when still.
struct DeckLiveBars: View {
    @ObservedObject var feed: DeckLevelFeed
    var color: Color = DeckLamp.screenInk
    var live = true

    var body: some View {
        DeckLevelBars(levels: live ? feed.history.values : [], color: color, accentCount: live ? 1 : 0)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Microphone level")
            .accessibilityValue(live ? "\(Int(feed.level * 100)) percent" : "Off")
    }
}
