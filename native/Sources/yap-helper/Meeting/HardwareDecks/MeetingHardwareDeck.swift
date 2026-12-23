import SwiftUI

// MARK: - The deck of a meeting being recorded

/// What the live-meeting deck draws.
struct MeetingDeckContent: Equatable {
    var elapsed: Double = 0
    var isPaused = false
    /// The user's own microphone is muted. Call audio is still recorded.
    var isMicMuted = false
    /// Microphone and call audio on separate tracks, or the room through one microphone.
    var dualChannel = true
    /// The last few turns heard, oldest first.
    var lines: [DeckTranscriptLine] = []
    var speakers = 0
    var marks = 0
    var cameraSnaps = 0
    var screenGrabs = 0
    var files = 0
    var slides = 0
    /// A window is being watched for slides.
    var isCatchingSlides = false
    /// What the stop key is called here: `Stop`, `Leave` or `End Room`.
    var stopLabel = "Stop"
    var stopHelp = "Stop recording"

    var statusLabel: String { isPaused ? "Paused" : (isMicMuted ? "Mic Muted" : "Recording") }

    /// What VoiceOver reads for the clock.
    var spoken: String {
        var parts = ["\(DeckClock.elapsed(elapsed)) elapsed", dualChannel ? "Mac microphone and call audio" : "Room microphone"]
        if isMicMuted { parts.append("your microphone is muted") }
        if speakers > 0 { parts.append("\(speakers) \(speakers == 1 ? "speaker" : "speakers")") }
        return parts.joined(separator: ", ")
    }
}

/// What the live-meeting deck's keys do. Every one reaches the meeting controller or the
/// attachment store.
struct MeetingDeckActions {
    var stop: () -> Void = {}
    var togglePause: () -> Void = {}
    var mark: () -> Void = {}
    var snap: () -> Void = {}
    var grabScreen: () -> Void = {}
    var chooseFiles: () -> Void = {}
    /// Chooses a window to catch slides from, or stops. Without it there is no key.
    var catchSlides: (() -> Void)? = nil
    var attach: ([URL]) -> Void = { _ in }
    /// The live mic picker. Without one there is no button for it.
    var mics: LiveMicPickerModel? = nil
}

/// The deck beside a meeting's notes while it is being recorded, in the style chosen in
/// Settings: the clock, the levels and the last line heard; Stop, Pause and Mark; Snap, Region
/// and Attach; and what was attached so far.
struct MeetingHardwareDeck<Visuals: View>: View {
    let deck: DeckTheme
    let content: MeetingDeckContent
    let actions: MeetingDeckActions
    @ObservedObject var micFeed: DeckLevelFeed
    @ObservedObject var callFeed: DeckLevelFeed
    @ViewBuilder var visuals: Visuals

    private var live: Bool { !content.isPaused }

    var body: some View {
        VStack(spacing: 0) {
            readout
            if let mics = actions.mics {
                DeckMicButton(deck: deck, picker: mics, feed: micFeed, live: live, muted: content.isMicMuted)
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
            }
            keys.padding(.horizontal, 14).padding(.vertical, 16)
            DeckSeam(deck: deck)
            visuals.padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 16)
            Spacer(minLength: 0).layoutPriority(-1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(deck.chassis)
    }

    // MARK: Readout

    @ViewBuilder private var readout: some View {
        switch deck.style {
        case .monolith:
            VStack(spacing: 0) {
                MeetingMonolithPlatter(content: content, micFeed: micFeed, callFeed: callFeed)
                    .frame(minHeight: 228, maxHeight: 280)
                    .padding(.vertical, 18)
                DeckOLED(radius: 9) {
                    lastLine
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                }
                .frame(height: 42)
                .padding(.horizontal, 14)
            }
        case .teComposer, .alabaster:
            VStack(spacing: 0) {
                DeckOLED(radius: 12) { screen.padding(16) }
                    .frame(minHeight: 190, maxHeight: 270)
                // It gives way first: the mic button under it takes its place in a low window.
                DeckGrille(deck: deck).frame(minHeight: actions.mics == nil ? 34 : 10, maxHeight: 130).padding(.top, 14)
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
        }
    }

    private var screen: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(DeckClock.elapsed(content.elapsed))
                    .font(.system(size: 36, weight: .light, design: .monospaced))
                    .foregroundStyle(DeckLamp.screenInk)
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: 8)
                HStack(spacing: 7) {
                    DeckStatusLight(deck: .teDark, input: content.ledInput, size: 5)
                    DeckLegend(content.statusLabel, size: 11, color: DeckLamp.screenInk.opacity(0.72))
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(content.isPaused ? "Meeting paused" : "Recording meeting")
            .accessibilityValue(content.spoken)
            DeckLiveBars(feed: micFeed, live: live)
                .frame(maxHeight: .infinity)
                .padding(.vertical, 14)
            lastLine.frame(height: 16)
        }
    }

    @ViewBuilder private var lastLine: some View {
        if let line = content.lines.last {
            DeckScreenLine(line: line, live: live)
        } else {
            Text(content.isPaused ? "Paused" : "Listening…")
                .font(.deckUI(12))
                .foregroundStyle(DeckLamp.screenInk.opacity(0.5))
        }
    }

    // MARK: Keys

    private static func spoken(_ label: String, _ n: Int, _ one: String, _ many: String) -> String {
        n == 0 ? label : "\(label), \(n) \(n == 1 ? one : many)"
    }

    private var transport: [DeckKey] {
        [
            DeckKey(
                label: content.stopLabel, spoken: content.stopLabel, symbol: "stop.fill", help: content.stopHelp,
                lit: deck.style == .monolith && live, action: actions.stop),
            DeckKey(
                label: content.isPaused ? "Resume" : "Pause", spoken: content.isPaused ? "Resume" : "Pause",
                symbol: content.isPaused ? "play.fill" : "pause.fill",
                help: content.isPaused ? "Resume recording" : "Pause recording without ending the meeting",
                lit: content.isPaused, action: actions.togglePause),
            DeckKey(
                label: "Mark", spoken: Self.spoken("Mark", content.marks, "mark", "marks"), symbol: "bookmark",
                help: "Bookmark this moment", count: content.marks, action: actions.mark),
        ]
    }

    private var capture: [DeckKey] {
        var keys = [
            DeckKey(
                label: "Snap", spoken: Self.spoken("Snap a photo or clip", content.cameraSnaps, "snap", "snaps"),
                symbol: "camera", help: "Open Quick Capture (⌥⌘C)", action: actions.snap),
            DeckKey(
                label: "Region", spoken: Self.spoken("Capture a region of the screen", content.screenGrabs, "grab", "grabs"),
                symbol: "rectangle.dashed", help: "Capture a region of the screen",
                action: actions.grabScreen),
            DeckKey(
                label: "Attach", spoken: Self.spoken("Attach files", content.files, "file", "files"), symbol: "paperclip",
                help: "Attach files, or drop them anywhere on the meeting",
                action: actions.chooseFiles),
        ]
        if let catchSlides = actions.catchSlides {
            let label = content.isCatchingSlides ? "Stop catching slides" : "Catch slides from a window"
            keys.append(DeckKey(
                label: "Slides", spoken: Self.spoken(label, content.slides, "slide", "slides"),
                symbol: "rectangle.on.rectangle", help: label, lit: content.isCatchingSlides, action: catchSlides))
        }
        return keys
    }

    @ViewBuilder private var keys: some View {
        if deck.style == .monolith {
            VStack(spacing: 14) {
                DeckRoundKeyRow(deck: deck, keys: transport, size: 44)
                DeckRoundKeyRow(deck: deck, keys: capture, size: 44)
            }
        } else {
            VStack(spacing: 8) {
                ForEach(Array([transport, capture].enumerated()), id: \.offset) { row, keys in
                    HStack(spacing: 8) {
                        ForEach(Array(keys.enumerated()), id: \.offset) { column, key in
                            DeckPad(deck: deck, key: key, accent: row == 0 && column == 0, height: 64)
                        }
                    }
                }
            }
        }
    }
}

/// The Monolith's platter for a meeting: the sweep is the meeting's clock on a sixty-minute
/// turn, the outer ring is the microphone's level written round and round, and the inner ring
/// is the call's. The white hub holds the clock, with a lamp for recording or paused.
struct MeetingMonolithPlatter: View {
    let content: MeetingDeckContent
    @ObservedObject var micFeed: DeckLevelFeed
    @ObservedObject var callFeed: DeckLevelFeed
    static let marks = 72

    var body: some View {
        let live = !content.isPaused
        let sweep = HourPlatterMath.sweep(elapsed: content.elapsed)
        let mic = micFeed.history.ring(slots: Self.marks, gap: 5)
        let call = callFeed.history.ring(slots: Self.marks, gap: 5)
        let legend = Color(deckHex: 0x8E8E8C)
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            // Every radius below is for a 196 pt platter.
            let k = side / 196
            ZStack {
                Circle().fill(Color.black)
                    .overlay(
                        Circle().strokeBorder(
                            LinearGradient(colors: [Color.black, Color.white.opacity(0.3)], startPoint: .top, endPoint: .bottom),
                            lineWidth: 1.25)
                    )
                Circle()
                    .fill(LinearGradient(colors: [Color(deckHex: 0x29292A), Color(deckHex: 0x1B1B1C)], startPoint: .top, endPoint: .bottom))
                    .padding(4 * k)
                Canvas { ctx, size in
                    let dial = DeckDial(ctx: ctx, centre: CGPoint(x: size.width / 2, y: size.height / 2))
                    for i in 0..<60 {
                        let a = Double(i) * 6
                        let major = i % 5 == 0
                        dial.tick(
                            a, from: (major ? 84 : 87) * k, to: 91 * k,
                            Color.white.opacity(a <= sweep ? (major ? 0.9 : 0.55) : (major ? 0.3 : 0.16)), width: major ? 1.3 : 0.9)
                    }
                    dial.tick(sweep, from: 80 * k, to: 93 * k, DeckLamp.orange, width: 2)
                    for i in 0..<Self.marks {
                        let a = Double(i) * 360 / Double(Self.marks)
                        let m = live ? (i < mic.marks.count ? mic.marks[i] : nil) : nil
                        let c = live && content.dualChannel ? (i < call.marks.count ? call.marks[i] : nil) : nil
                        dial.dot(a, radius: 75 * k, size: 2.4 * k, (m ?? 0) > 0.06 ? Color(deckHex: 0xF2F2EE).opacity(0.45 + 0.55 * Double(m ?? 0)) : Color.white.opacity(0.1))
                        dial.dot(a, radius: 67 * k, size: 2.4 * k, (c ?? 0) > 0.06 ? DeckLamp.amber.opacity(0.45 + 0.55 * Double(c ?? 0)) : Color.white.opacity(0.1))
                    }
                }
                ForEach(Array(["00", "15", "30", "45"].enumerated()), id: \.offset) { i, label in
                    Text(label)
                        .font(.deckUI(7.4 * k, .medium).monospacedDigit())
                        .foregroundStyle(legend)
                        .offset(x: [0.0, 55, 0, -55][i] * k, y: [-55.0, 0, 55, 0][i] * k)
                }
                Circle().fill(Color.black).frame(width: 90 * k, height: 90 * k)
                Circle()
                    .fill(LinearGradient(colors: [Color.white, Color(deckHex: 0xE8E8E5)], startPoint: .top, endPoint: .bottom))
                    .frame(width: 78 * k, height: 78 * k)
                VStack(spacing: 2) {
                    DeckStatusLight(deck: .monolithLight, input: content.ledInput, size: 5).padding(.bottom, 3)
                    Text(DeckClock.elapsed(content.elapsed))
                        .font(.deckUI((content.elapsed >= 3600 ? 13 : 15.5) * k, .medium).monospacedDigit())
                        .foregroundStyle(Color(deckHex: 0x1C1C1C))
                    if content.isPaused { DeckLegend("Paused", size: 10, color: Color(deckHex: 0x646462)) }
                }
            }
            .frame(width: side, height: side)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(content.isPaused ? "Meeting paused" : "Recording meeting")
        .accessibilityValue(content.spoken)
        .help(content.dualChannel ? "Outer ring: your microphone. Inner ring: call audio." : "Outer ring: the room microphone.")
    }
}

// MARK: - The column beside a live meeting

/// The deck column of the live-meeting view: reads the meeting from the store, samples its
/// levels only while it is on screen, and shows what was attached. In a window too small for
/// it, it folds down to a rail of the capture keys.
struct LiveMeetingDeckColumn: View {
    @ObservedObject var store: AppStore
    @ObservedObject var attachments: LocalAttachmentsModel
    @ObservedObject private var slides = SlideCatcher.shared
    let layout: DeckLayout
    let style: HardwareDeckStyle
    /// Chassis left bare at the top, where the window's traffic lights sit over the column.
    var topInset: CGFloat = 0
    let onStop: () -> Void
    let onOpenPhoto: (AmbientSyncedPhoto) -> Void
    let onExpand: () -> Void

    @Environment(\.colorScheme) private var scheme
    @StateObject private var micFeed = DeckLevelFeed()
    @StateObject private var callFeed = DeckLevelFeed()

    private var deck: DeckTheme { DeckTheme.resolve(style, scheme: scheme) }
    private var meetingId: String? { store.activeMeetingId }
    private var mine: [AmbientLocalAttachment] { attachments.meeting(meetingId) }

    private var content: MeetingDeckContent {
        let mine = mine
        var content = MeetingDeckContent()
        content.elapsed = store.meetingElapsedSeconds
        content.isPaused = store.isMeetingPaused
        content.isMicMuted = store.isMeetingMicMuted
        content.dualChannel = store.meetingActiveCaptureMode == .dualChannel
        content.marks = store.activeMeetingMoments.count
        content.cameraSnaps = mine.filter { $0.source == .cameraPhoto || $0.source == .cameraVideo }.count
        content.screenGrabs = mine.filter { $0.source == .screenGrab }.count
        content.files = mine.filter { $0.source == .droppedFile }.count
        content.slides = mine.filter { $0.source == .slide }.count
        content.isCatchingSlides = slides.phase == .catching
        let spoken = store.meetingLiveSegments.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        content.speakers = Set(spoken.map(\.speakerId)).count
        content.lines = spoken.suffix(4).map { seg in
            let isYou = seg.speakerId == "YOU"
            return DeckTranscriptLine(
                id: seg.id, name: isYou ? "You" : seg.speakerLabel,
                color: MeetingSpeakerPalette.color(
                    forLabel: seg.speakerLabel, fallbackIndex: 1, isYou: isYou, profiles: store.speakerProfiles),
                text: seg.text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        switch store.collabRoom.phase {
        case .hosting:
            content.stopLabel = store.collabRoom.participants.count >= 2 ? "Leave" : "End Room"
            content.stopHelp = "Leave or end the room"
        case .standbyHost, .peer:
            content.stopLabel = "Leave"
            content.stopHelp = "Leave the room; your recording is kept"
        default:
            content.stopLabel = "Stop"
            content.stopHelp = "Stop recording and save the meeting"
        }
        return content
    }

    private var actions: MeetingDeckActions {
        MeetingDeckActions(
            stop: onStop,
            togglePause: { store.onTogglePauseMeeting?() },
            mark: { store.onAddMeetingMoment?(false) },
            snap: { store.onToggleQuickCapture?() },
            grabScreen: { store.grabScreenRegion() },
            chooseFiles: { store.chooseFilesToAttach() },
            catchSlides: slides.isAvailable ? { slides.toggle() } : nil,
            attach: { urls in store.attachToLive(urls: urls) },
            mics: store.meetingMicPicker)
    }

    private var meetingStart: Date? {
        store.meetingSessions.first { $0.id == meetingId }?.createdDate
    }

    /// How wide the column is drawn in `layout`.
    static func width(_ layout: DeckLayout, style: HardwareDeckStyle) -> CGFloat {
        switch layout {
        case .full(let scale): return style.meetingDesignSize.width * scale
        case .rail: return DeckLayout.railWidth
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if topInset > 0 { Rectangle().fill(deck.chassisTop).frame(height: topInset) }
            column
        }
        .frame(width: Self.width(layout, style: style))
        .background {
            TabVisibilityReader { active, onScreen in
                Color.clear
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
                    .onChange(of: "\(active)|\(onScreen)|\(store.isMeetingPaused)|\(layout == .rail)", initial: true) { _, _ in
                        syncFeeds(visible: active && onScreen)
                    }
            }
        }
        .onDisappear {
            micFeed.stop()
            callFeed.stop()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(style.title) meeting deck")
    }

    @ViewBuilder private var column: some View {
        Group {
            switch layout {
            case .full(let scale):
                DeckScaledColumn(design: style.meetingDesignSize, scale: scale) { _ in
                    MeetingHardwareDeck(
                        deck: deck, content: content, actions: actions, micFeed: micFeed, callFeed: callFeed
                    ) {
                        DeckAttachedVisualsStrip(
                            deck: deck,
                            visuals: DeckVisual.merged(photos: store.meetingPhotos(for: meetingId), attachments: mine),
                            meetingStart: meetingStart, privacy: attachments.privacy,
                            photoPreviewImages: store.meetingPhotoPreviewImages,
                            attachmentPreviewImages: attachments.previewImages,
                            onOpenPhoto: onOpenPhoto, onDelete: { attachments.remove($0) })
                    }
                }
            case .rail:
                rail.frame(width: DeckLayout.railWidth)
            }
        }
    }

    /// The levels are sampled only while the deck is drawn in full, in front, and recording.
    private func syncFeeds(visible: Bool) {
        if let preview = store.meetingDeckPreview {
            micFeed.applyPreview(preview.micLevels)
            callFeed.applyPreview(preview.callLevels)
            return
        }
        // On the rail as well: the list of microphones opens from there, with the level in it.
        guard visible, !store.isMeetingPaused, layout != .rail || store.meetingMicPicker != nil,
              let mic = store.meetingMicLevelProvider
        else {
            micFeed.stop()
            callFeed.stop()
            return
        }
        micFeed.start(mic)
        if layout != .rail, let call = store.meetingSystemLevelProvider { callFeed.start(call) } else { callFeed.stop() }
    }

    /// The deck folded down for a small window: the capture keys, each still real.
    private var rail: some View {
        MeetingDeckRail(deck: deck, content: content, actions: actions, micFeed: micFeed, onExpand: onExpand)
    }
}

/// The live-meeting deck folded to a strip of its capture keys.
struct MeetingDeckRail: View {
    let deck: DeckTheme
    let content: MeetingDeckContent
    let actions: MeetingDeckActions
    let micFeed: DeckLevelFeed
    let onExpand: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            DeckExpandButton(deck: deck, action: onExpand)
            DeckStatusLight(deck: deck, input: content.ledInput, size: 5)
                .padding(.bottom, 2)
            if let mics = actions.mics {
                DeckMicButton(
                    deck: deck, picker: mics, feed: micFeed, live: !content.isPaused, muted: content.isMicMuted, look: .rail)
            }
            key("bookmark", "Bookmark this moment", action: actions.mark)
            key("camera", "Snap a photo or clip", action: actions.snap)
            key("rectangle.dashed", "Capture a region of the screen", action: actions.grabScreen)
            key("paperclip", "Attach files", action: actions.chooseFiles)
            if let catchSlides = actions.catchSlides {
                let name = content.isCatchingSlides ? "Stop catching slides" : "Catch slides from a window"
                DeckRailKey(deck: deck, key: DeckKey(
                    label: name, spoken: name, symbol: "rectangle.on.rectangle", help: name, lit: content.isCatchingSlides,
                    action: catchSlides))
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(deck.chassis)
    }

    private func key(_ symbol: String, _ name: String, action: @escaping () -> Void) -> some View {
        DeckRailKey(deck: deck, key: DeckKey(label: name, spoken: name, symbol: symbol, help: name, action: action))
    }
}

/// Fixed levels for an off-screen render of the live-meeting deck (`AppStore.meetingDeckPreview`).
struct MeetingDeckPreview {
    var micLevels: [Float] = []
    var callLevels: [Float] = []
    /// The style to draw, whatever is kept in `UserDefaults`.
    var style: HardwareDeckStyle? = nil
}

// MARK: - What was attached to a meeting, outside a deck

/// What was dropped, snapped or grabbed on this Mac for a meeting, as one calm row under its
/// title, beside the iPhone's photos. Draws nothing when there is none.
struct MeetingLocalAttachmentsBar: View {
    @ObservedObject var attachments: LocalAttachmentsModel
    let meetingId: String?
    /// When the meeting began, so a tile can say when on its clock the thing arrived.
    var meetingStart: Date? = nil

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let mine = attachments.meeting(meetingId)
        if !mine.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "paperclip").font(.system(size: 9.5))
                    Text("\(mine.count) \(mine.count == 1 ? "attachment" : "attachments")")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 9) {
                        ForEach(mine) { attachment in tile(attachment) }
                    }
                    .padding(.vertical, 1)
                }
            }
        }
    }

    private func tile(_ attachment: AmbientLocalAttachment) -> some View {
        let seconds = attachment.timestampSeconds
            ?? meetingStart.map { max(0, attachment.capturedAt.timeIntervalSince($0)) }
        let page = attachment.media == .pdf || attachment.media == .other
        return Button { AmbientAttachmentActions.quickLook(attachment, privacy: attachments.privacy) } label: {
            VStack(alignment: .leading, spacing: 3) {
                AmbientAttachmentThumbnail(
                    attachment: attachment, width: page ? 46 : MeetingSyncedPhotosBar.thumbWidth,
                    height: MeetingSyncedPhotosBar.thumbHeight, cornerRadius: page ? 3 : 6, privacy: attachments.privacy,
                    previewImage: attachments.previewImages[attachment.id])
                .frame(width: MeetingSyncedPhotosBar.thumbWidth, alignment: .leading)
                HStack(spacing: 3) {
                    Image(systemName: attachment.symbol).font(.system(size: 8))
                    Text(attachment.kindLabel).font(.system(size: 9.5, weight: .medium)).lineLimit(1)
                }
                .foregroundStyle(.secondary)
                Text(seconds.map(MeetingFormatting.clock) ?? AmbientFormat.time.string(from: attachment.capturedAt))
                    .font(.system(size: 9.5).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .frame(width: MeetingSyncedPhotosBar.thumbWidth, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(attachment.kindLabel) · \(attachment.displayName)")
        .accessibilityLabel("\(attachment.kindLabel), \(attachment.displayName)")
        .accessibilityHint("Opens Quick Look")
        .contextMenu {
            AmbientAttachmentMenu(attachment: attachment, privacy: attachments.privacy) { attachments.remove(attachment) }
        }
    }
}

/// What just happened to an attachment, for a few seconds: attached, or why it was not.
struct MeetingAttachmentNotice: View {
    @ObservedObject var attachments: LocalAttachmentsModel

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            if let notice = attachments.notice {
                HStack(spacing: 7) {
                    Image(systemName: notice.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(notice.isError ? Color.orange : Color.green)
                    Text(notice.text)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .frame(maxWidth: 340, alignment: .leading)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
                )
                .padding(14)
                .transition(.opacity.combined(with: .offset(y: 4)))
                .accessibilityAddTraits(.isStaticText)
            }
        }
        .animation(.easeOut(duration: 0.18), value: attachments.notice)
        .allowsHitTesting(false)
    }
}
