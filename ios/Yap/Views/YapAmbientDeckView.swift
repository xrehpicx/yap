import SwiftUI
import YapCore

// The Ambient tab's hardware: what Yap is hearing right now, and the keys for it.
//
//   Console   the first thing on the page: what is going on and for how long, and a pane
//             with the newest of what was heard (`YapAmbientDeckView`)
//   Dock      pinned over the tab bar, in reach of a thumb: Mark, Camera, Listen or Stop,
//             Catch-Up, Meeting (`YapAmbientDockView`)
//
// They are the same parts in the same places on every housing. The housing chosen in
// Settings (`YapDeck`) says what they are made of: black glass on Monolith and the sampler,
// a strip pressed into the panel on Alabaster; round keys on two of them, pads on the third.
//
// With a Mac paired, both show and control this iPhone or any of the Macs: the switcher at
// the head of the console says which (`YapAmbientDeckSwitcher`). On a Mac, what is on the
// console is what that Mac says of itself, and the keys are sent to it.
//
// Nothing here is made up, and nothing is said twice. With Privacy Lock on, what was said is
// not on it.

// MARK: - What a Deck Shows

/// What the Ambient deck is showing, worked out once from the app's state.
struct YapAmbientDeckData {
    enum Phase: Equatable {
        case standby
        case listening
        /// Listening, with the microphone taken by a call or a dictation.
        case paused
        /// A meeting is being recorded, and has the microphone.
        case meeting(isPaused: Bool)

        var isLive: Bool {
            self == .listening || self == .meeting(isPaused: false)
        }

        var isOn: Bool {
            self != .standby
        }
    }

    /// One line that was heard.
    struct Line: Identifiable {
        let id: UUID
        let speaker: String
        let text: String
        let time: Date
        let tint: YapSpeakerTint
    }

    var phase: Phase
    /// When what is running began: Ambient Listening, or the meeting.
    var since: Date?
    /// The newest lines, oldest first. Empty under Privacy Lock.
    var lines: [Line]
    var voiceCount: Int
    var wordCount: Int
    var isLocked: Bool
    /// The newest photo or clip of today. `nil` under Privacy Lock.
    var visual: YapVisualMoment?
    var isVisualSynced: Bool
    var isPaired: Bool
    var marksToday: Int
    var catchUpCount: Int
    /// The Mac the audio is streamed to. `nil` while it stays on this iPhone.
    var streamingMac: String?
    /// The paired Mac the deck is showing. `nil` for this iPhone.
    var mac: YapPairedMacLiveStatus?
    /// Paused by Flip to Pause, and not because the microphone is gone.
    var isFlipPaused = false
    /// Why is said under the deck (`YapGhostPausedBanner`).
    var isGhostPaused = false

    /// The microphone's level is this iPhone's own: a Mac does not send its.
    var showsLevel: Bool {
        phase.isLive && mac == nil
    }

    /// `Listening`, `Standby`.
    var statusWord: String {
        if let mac { return mac.state.label }
        switch phase {
        case .standby: return "Standby"
        case .listening: return "Listening"
        case .paused: return "Paused"
        case .meeting(let isPaused): return isPaused ? "Paused" : "Recording"
        }
    }

    /// `3 voices · 612 words`. `nil` before the first word, and under Privacy Lock.
    var counts: String? {
        guard !isLocked, wordCount > 0 else { return nil }
        let voices = voiceCount == 1 ? "1 voice" : "\(voiceCount) voices"
        let words = wordCount == 1 ? "1 word" : "\(wordCount.formatted()) words"
        return "\(voices) · \(words)"
    }

    /// What the pane says when there is no line to show. Why it is paused is not here: the
    /// pane says that whether there are lines or not (`pauseReason`).
    var placeholder: String {
        if let mac { return mac.placeholder }
        switch phase {
        case .standby: return "Nothing heard yet today"
        case .meeting(let isPaused): return isPaused ? "Meeting paused" : "Recording meeting"
        case .listening: return "Listening for the first words"
        case .paused: return "Paused"
        }
    }

    /// Why nothing is being heard although Ambient Listening is on. `nil` when it is not
    /// paused, and for a Mac, which does not say.
    var pauseReason: String? {
        guard mac == nil, phase == .paused else { return nil }
        if isGhostPaused { return "Paused" }
        guard isFlipPaused else { return "Paused · the microphone is in use elsewhere" }
        // Turned back over with the lock on, it stays paused: say what for.
        return isLocked ? "Paused until Privacy Lock is off" : "Paused · this iPhone was turned face down"
    }

    /// What was said is hidden by this iPhone's own Privacy Lock, which can be turned off
    /// from here. A Mac's vault cannot.
    var canUnlock: Bool {
        mac?.isPrivacyLocked ?? isLocked
    }

    @MainActor
    init(model: YapAppModel, visual: YapVisualCaptureService, now: Date = Date()) {
        // As the timeline under it has it (`AmbientTabView`).
        let isLocked = model.settings.privacyLockEnabled || visual.isPrivacyLocked
        self.isLocked = isLocked
        if model.activeMeeting != nil {
            phase = .meeting(isPaused: model.isMeetingHeld)
            since = model.activeMeeting?.startedAt
        } else if model.isAmbientListening {
            phase = model.isAmbientPaused ? .paused : .listening
            since = model.ambientListeningSince
            isFlipPaused = !model.speechService.isAmbientCapturePaused && model.isAmbientFlipPaused
            isGhostPaused = !model.speechService.isAmbientCapturePaused && model.isGhostPaused
        } else {
            phase = .standby
            since = nil
        }

        // What this session heard: since it began. In standby, the day so far.
        let calendar = Calendar.current
        let from = since ?? calendar.startOfDay(for: now)
        let heard = model.turns.withoutOneRoomDuplicates(from: from)
        let speakers = heard.reduce(into: [String]()) { list, turn in
            if !list.contains(turn.speaker) { list.append(turn.speaker) }
        }
        voiceCount = speakers.count
        wordCount = heard.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
        let tints = YapSpeakerPalette.tints(for: speakers)
        lines = isLocked ? [] : heard.suffix(6).map { turn in
            Line(
                id: turn.id, speaker: turn.speaker, text: turn.text, time: turn.timestamp,
                tint: YapSpeakerPalette.tint(for: turn.speaker, in: tints)
            )
        }

        let today = YapVibesDates.dayKey(for: now, calendar: calendar)
        let newest = isLocked ? nil : visual.moments.first {
            YapVibesDates.dayKey(for: $0.capturedAt, calendar: calendar) == today
        }
        self.visual = newest
        isVisualSynced = newest?.isSyncedToMac ?? false
        isPaired = model.sync.isPaired
        marksToday = model.bookmarks.filter {
            YapVibesDates.dayKey(for: $0.timestamp, calendar: calendar) == today
        }.count
        catchUpCount = isLocked ? 0 : model.catchUpSummary.bullets.count

        streamingMac = model.ambientStreamingMacName
    }

    /// The deck for a paired Mac, from what it last said. It says no more than its latest
    /// line, and that only with neither this iPhone's Privacy Lock nor its own vault on.
    init(mac: YapPairedMacLiveStatus) {
        self.mac = mac
        switch mac.state {
        case .listening: phase = .listening
        case .paused: phase = .paused
        case .meeting: phase = .meeting(isPaused: false)
        case .meetingPaused: phase = .meeting(isPaused: true)
        case .checking, .standby, .offline: phase = .standby
        }
        since = mac.session?.status.startedAt.map(Date.init(timeIntervalSince1970:))
        lines = mac.latestLine.map {
            [Line(id: mac.macID, speaker: "", text: $0, time: Date(), tint: YapSpeakerPalette.you)]
        } ?? []
        voiceCount = 0
        wordCount = 0
        isLocked = mac.hidesWords
        visual = nil
        isVisualSynced = false
        isPaired = true
        marksToday = mac.session?.status.markCount ?? 0
        catchUpCount = 0
        streamingMac = nil
    }

    /// The clock of what is running: `42:18`. `0:00` in standby.
    func clock(at now: Date, meetingElapsed: TimeInterval?) -> String {
        if let mac {
            return YapElapsedFormat.clock(mac.elapsed(at: now))
        }
        if case .meeting = phase {
            return YapElapsedFormat.clock(meetingElapsed ?? 0)
        }
        guard let since, phase != .standby else { return "0:00" }
        return YapElapsedFormat.clock(now.timeIntervalSince(since))
    }

    /// What a photo is, in a few words: its caption, the first of its text, or when it was
    /// taken.
    func visualDetail(_ moment: YapVisualMoment) -> String {
        if let caption = moment.trimmedCaption { return caption }
        if let text = moment.trimmedOCRText {
            return YapVisualOCRText.preview(text, lines: 1, limit: 60)
        }
        let time = moment.capturedAt.formatted(date: .omitted, time: .shortened)
        if let video = moment.video {
            return "\(video.durationLabel) · \(time)"
        }
        return time
    }

    /// `Waiting to sync`, while a photo is on its way to a paired Mac. Once it is there, or
    /// when it stays here, there is nothing to say.
    func visualStatus(_ moment: YapVisualMoment) -> String? {
        moment.syncStatus(isPaired: isPaired)
    }
}

extension YapVisualMoment {
    /// `Waiting to sync`, for the console and for the photo's row on the rail alike.
    func syncStatus(isPaired: Bool) -> String? {
        goesToMac && isPaired && !isSyncedToMac ? "Waiting to sync" : nil
    }
}

extension YapAmbientDeckData {
    /// The status light for what the deck shows, on this iPhone or on a paired Mac.
    func light(_ deck: YapDeck, size: CGFloat = 5) -> YapDeckStatusLight {
        var isMeeting = false
        if case .meeting = phase { isMeeting = true }
        return YapDeckStatusLight(
            deck: deck, isRecording: isMeeting, isListening: !isMeeting && phase.isOn, isHeld: phase.isOn && !phase.isLive,
            // Not for a Mac that does not answer: nothing is on there as far as this knows.
            isOnMac: mac?.state.isReachable ?? (streamingMac != nil), size: size
        )
    }
}

// MARK: - What Its Keys Do

/// What the console and the dock are both drawn from, worked out in one place: the same data
/// and the same actions, whichever of them is asking.
@MainActor
struct YapAmbientDeckModel {
    let model: YapAppModel
    let visual: YapVisualCaptureService
    var onOpenVisual: (YapVisualMoment) -> Void = { _ in }
    let onToast: (String) -> Void

    var deck: YapDeck { model.deck }

    /// The Mac on the deck, or this iPhone.
    func data() -> YapAmbientDeckData {
        model.ambientDeckMac.map { YapAmbientDeckData(mac: $0) } ?? YapAmbientDeckData(model: model, visual: visual)
    }

    func actions(_ data: YapAmbientDeckData) -> YapAmbientDeckActions {
        if let mac = data.mac {
            return YapAmbientDeckActions(
                toggleListening: {
                    if let action = mac.state.listenAction { send(action) }
                },
                keys: keys(for: mac),
                openVisual: onOpenVisual,
                send: send,
                pending: model.pendingDeckAction
            )
        }
        return YapAmbientDeckActions(
            toggleListening: {
                if model.activeMeeting != nil {
                    model.showMeetingsTab(.meetings, route: .live)
                } else {
                    model.toggleAmbientListening()
                }
            },
            keys: keys(data),
            openVisual: onOpenVisual,
            send: send
        )
    }

    private func send(_ action: YapRemoteMacActionKind) {
        model.sendDeckAction(action, onToast: onToast)
    }

    /// The same four keys, for a paired Mac. Camera stays this iPhone's: what it takes goes
    /// to the paired Macs by itself.
    private func keys(for mac: YapPairedMacLiveStatus) -> [YapDeckKey] {
        let deck = model.deck
        let state = mac.state
        let isTE = deck.style == .teComposer
        let isFree = model.pendingDeckAction == nil
        let marks = mac.session?.status.markCount ?? 0
        let recordHint: String
        switch state {
        case .meeting: recordHint = "Pause Meeting on \(mac.name)"
        case .meetingPaused: recordHint = "Resume Meeting on \(mac.name)"
        default: recordHint = "Record Meeting on \(mac.name)"
        }
        return [
            YapDeckKey(
                id: "ambient_mac_mark_button",
                label: "Mark",
                symbol: "bookmark",
                isEnabled: isFree && state.canMark,
                accessibilityLabel: "Mark Moment on \(mac.name)",
                accessibilityValue: marks == 0 ? "" : "\(marks) in this session",
                accessibilityHint: state.canMark ? "" : "Available while \(mac.name) is listening",
                action: { send(.markMoment) }
            ),
            cameraKey,
            YapDeckKey(
                id: "ambient_mac_catchup_button",
                label: "Catch-Up",
                symbol: mac.hidesWords ? "lock" : "sparkles",
                tone: isTE ? .ivory : .plain,
                isEnabled: isFree && state.canCatchUp && !mac.hidesWords,
                accessibilityLabel: "Catch Up from \(mac.name)",
                accessibilityHint: mac.hidesWords ? "Not available while what was said is locked" : "Summarizes the last few minutes",
                action: { send(.catchUp) }
            ),
            YapDeckKey(
                id: "ambient_mac_record_button",
                label: state.recordTitle,
                symbol: state == .meeting ? "pause.fill" : (state == .meetingPaused ? "play.fill" : "record.circle"),
                tone: isTE ? .orange : .plain,
                tint: isTE ? nil : YapDeckInk.orange,
                lamp: state == .meeting ? (isTE ? .white : YapDeckInk.red) : nil,
                isEnabled: isFree && state.recordAction != nil,
                accessibilityLabel: recordHint,
                action: {
                    if let action = state.recordAction { send(action) }
                }
            )
        ]
    }

    private var cameraKey: YapDeckKey {
        YapDeckKey(
            id: "ambient_snap_button",
            label: "Camera",
            symbol: "camera",
            accessibilityLabel: "Snap Whiteboard",
            accessibilityHint: "Press and hold to record a clip",
            action: { visual.openCamera(from: .ambientTab) },
            holdAction: { visual.openCamera(from: .ambientTab, media: .video) }
        )
    }

    /// Mark, Camera, Catch-Up, Meeting: the same four on every housing, in the order the dock
    /// has them.
    private func keys(_ data: YapAmbientDeckData) -> [YapDeckKey] {
        let isMeeting = model.activeMeeting != nil
        let deck = model.deck
        return [
            YapDeckKey(
                id: "ambient_mark_moment_button",
                label: "Mark",
                symbol: "bookmark",
                isEnabled: model.canMarkMoment,
                accessibilityLabel: "Mark Moment",
                accessibilityValue: data.marksToday == 0 ? "" : "\(data.marksToday) today",
                accessibilityHint: model.canMarkMoment ? "" : "Available while Yap is listening",
                action: {
                    if model.markMoment() != nil {
                        onToast("Moment Marked")
                    }
                }
            ),
            cameraKey,
            YapDeckKey(
                id: "ambient_open_catchup_button",
                label: "Catch-Up",
                symbol: "sparkles",
                tone: deck.style == .teComposer ? .ivory : .plain,
                accessibilityLabel: "Catch Up",
                accessibilityValue: data.catchUpCount > 0 ? "\(data.catchUpCount) ready" : "",
                accessibilityHint: "Summarizes the last few minutes",
                action: {
                    model.refreshCatchUp()
                    model.isShowingCatchUpSheet = true
                }
            ),
            YapDeckKey(
                id: "ambient_rec_meeting_button",
                label: "Meeting",
                symbol: "record.circle",
                tone: deck.style == .teComposer ? .orange : .plain,
                tint: deck.style == .teComposer ? nil : YapDeckInk.orange,
                // The key it is lit on is orange on the sampler: red would be lost there.
                lamp: isMeeting ? (deck.style == .teComposer ? .white : YapDeckInk.red) : nil,
                accessibilityLabel: isMeeting ? "Open Live Meeting" : "Record Meeting",
                accessibilityHint: isMeeting ? "" : "Ambient Listening, if on, carries on underneath",
                action: {
                    // Ambient Listening, if on, carries on underneath: nothing is interrupted.
                    if isMeeting || model.startMeeting(titled: "") {
                        model.showMeetingsTab(.meetings, route: .live)
                    }
                }
            )
        ]
    }
}

struct YapAmbientDeckActions {
    /// What the dock's primary key does.
    var toggleListening: () -> Void
    /// The four either side of it: Mark, Camera, Catch-Up, Meeting.
    var keys: [YapDeckKey]
    var openVisual: (YapVisualMoment) -> Void
    /// A control for the Mac on the deck.
    var send: (YapRemoteMacActionKind) -> Void
    /// The one that is on its way.
    var pending: YapRemoteMacActionKind?
}

// MARK: - Console

/// The head of the Ambient tab: a line that says what is going on, and a pane with the newest
/// of what was heard. It is as tall as what it has to say, so the day starts on the same
/// screen.
struct YapAmbientDeckView: View {
    let onOpenVisual: (YapVisualMoment) -> Void
    let onToast: (String) -> Void
    /// How tall the console came out, without its lip.
    let onHeight: (CGFloat) -> Void

    @Environment(\.yapIsDeckShown) private var isShown

    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var visual = YapVisualCaptureService.shared

    var body: some View {
        let shared = YapAmbientDeckModel(model: model, visual: visual, onOpenVisual: onOpenVisual, onToast: onToast)
        let deck = shared.deck
        let data = shared.data()
        let actions = shared.actions(data)
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                YapAmbientStatusRow(deck: deck, data: data, actions: actions)
                YapAmbientPane(deck: deck, data: data, actions: actions)
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .padding(.bottom, 4)
            .frame(maxWidth: .infinity)
            .background(deck.chassis)
            .yapDeckSurface(deck)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeight($0) }
            YapDeckLip(deck: deck).zIndex(-1)
        }
        .background {
            GeometryReader { geo in
                Color.clear.preference(
                    key: YapDeckOffsetKey.self, value: -geo.frame(in: .scrollView).minY
                )
            }
        }
        .onAppear { YapDeckMeter.shared.watch() }
        .onDisappear { YapDeckMeter.shared.unwatch() }
        // The bar it has gone under is the page's by now, and glass: a dark deck would stand behind it.
        .opacity(isShown ? 1 : 0)
        .animation(.easeInOut(duration: 0.2), value: isShown)
        .animation(.snappy(duration: 0.22), value: data.phase)
        .animation(.snappy(duration: 0.22), value: data.isLocked)
        .animation(.snappy(duration: 0.22), value: data.mac?.state)
        .animation(.snappy(duration: 0.22), value: model.ambientDeckDevice)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ambient_deck")
    }
}

/// `● Listening  42:18      3 voices · 612 words`, and in front of it which device, once
/// there is more than one. The counts give way first: the day's own are on the timeline.
/// Only when the audio goes to a paired Mac does it say where it goes.
private struct YapAmbientStatusRow: View {
    let deck: YapDeck
    let data: YapAmbientDeckData
    let actions: YapAmbientDeckActions

    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(counts: true, micName: true)
            row(counts: true, micName: false)
            row(counts: false, micName: false)
        }
        // The switcher is 44 pt to a thumb. The row is no taller for it: it reaches into
        // the padding above and below.
        .frame(height: 32)
    }

    private func row(counts showsCounts: Bool, micName showsMicName: Bool) -> some View {
        HStack(spacing: 8) {
            if !model.pairedMacStatuses.isEmpty {
                YapAmbientDeckSwitcher(deck: deck, actions: actions)
                    .padding(.trailing, 2)
            }
            data.light(deck, size: 8)
            YapDeckLegend(data.statusWord, size: 15, color: deck.ink, weight: .semibold, fitted: !showsCounts)
                .accessibilityIdentifier("ambient_deck_status")
            if data.phase.isOn {
                YapAmbientDeckClock(data: data) { clock in
                    Text(clock)
                        .font(.deckMono(14))
                        .foregroundStyle(deck.ink2)
                        .lineLimit(1)
                        .fixedSize()
                }
                .accessibilityIdentifier("ambient_deck_clock")
            }
            Spacer(minLength: 6)
            if let mac = data.streamingMac {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(deck.ink2)
                    .accessibilityLabel("Streaming to \(mac)")
                    .accessibilityIdentifier("ambient_route")
            }
            if showsCounts, let counts = data.counts {
                YapDeckLegend(counts, size: 13, color: deck.ink2, weight: .regular)
                    .accessibilityIdentifier("ambient_deck_counts")
            }
            // This iPhone's microphone, and only while it is on: a Mac's is chosen on the Mac.
            if data.mac == nil, data.phase.isOn {
                YapLiveMicButton(
                    deck: deck, isHeld: !data.phase.isLive, isMuted: model.isMeetingMicMuted, showsName: showsMicName
                )
                .fixedSize()
            }
        }
        .padding(.horizontal, 4)
    }
}

// MARK: Pane

/// What was heard, on the housing's own screen. It is two sizes: tall while there is a
/// conversation to follow, short when there is one thing to say.
private struct YapAmbientPane: View {
    let deck: YapDeck
    let data: YapAmbientDeckData
    let actions: YapAmbientDeckActions

    private static let short: CGFloat = 64
    private static let tall: CGFloat = 132

    var body: some View {
        content
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("ambient_deck_live_line")
    }

    @ViewBuilder
    private var content: some View {
        if let mac = data.mac {
            if data.canUnlock, mac.state.hasSession {
                screen(height: Self.short) { locked }
            } else {
                // A Mac sends its latest line, and not who said it or when.
                screen(height: nil) { macLine(mac) }
            }
        } else if case .meeting(let isPaused) = data.phase {
            screen(height: Self.short) { meeting(isPaused: isPaused) }
        } else if data.isLocked {
            // Why it is paused is not something that was said: the lock does not hide it.
            screen(height: data.pauseReason == nil ? Self.short : 92) {
                VStack(alignment: .leading, spacing: 0) {
                    pauseLine.padding(.top, data.pauseReason == nil ? 0 : 10)
                    locked
                }
            }
        } else if data.phase == .standby {
            screen(height: Self.short) { standby }
        } else {
            screen(height: Self.tall) { conversation }
        }
    }

    /// Black glass on Monolith and the sampler, a strip pressed into the panel on Alabaster.
    @ViewBuilder
    private func screen(height: CGFloat?, @ViewBuilder content: () -> some View) -> some View {
        let inside = content().frame(maxWidth: .infinity, minHeight: height == nil ? Self.short - 5 : nil, alignment: .leading)
        switch deck.style {
        case .monolith, .teComposer:
            YapDeckOLED(radius: deck.style == .monolith ? 10 : 14) { inside }
                .frame(height: height)
                .fixedSize(horizontal: false, vertical: height == nil)
        case .alabaster:
            let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
            inside
                .frame(maxHeight: height == nil ? nil : .infinity, alignment: .topLeading)
                .frame(height: height)
                .background(shape.fill(Color.black.opacity(0.045)))
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(colors: [Color.black.opacity(0.12), Color.white], startPoint: .top, endPoint: .bottom),
                        lineWidth: 0.75)
                )
        }
    }

    // MARK: What is on it

    /// The last thing heard today, dimmed: it is over.
    private var standby: some View {
        HStack(alignment: .center, spacing: 10) {
            if let line = data.lines.last {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    YapAmbientSpeakerName(name: line.speaker, color: deck.voice(line.tint))
                    Text(line.text)
                        .font(.yap(14, relativeTo: .subheadline, limit: 1.25))
                        .foregroundStyle(deck.ink)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .opacity(0.74)
                .accessibilityElement(children: .combine)
            } else {
                quiet(data.placeholder)
            }
            thumbnail
        }
        .padding(.leading, 13)
        .padding(.trailing, data.visual == nil ? 13 : 7)
        .frame(maxHeight: .infinity)
    }

    /// The newest turns with the level under them, or why there are no new ones.
    private var conversation: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 6) {
                    pauseLine
                    if data.lines.isEmpty {
                        if data.pauseReason == nil { quiet(data.placeholder) }
                    } else {
                        turns
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .clipped()
                thumbnail
                    .padding(.top, -4)
                    .padding(.trailing, -6)
            }
            if data.showsLevel {
                YapAmbientLevelStrip(color: deck.style == .alabaster ? deck.ink : YapDeckInk.glass)
                    .frame(height: 16)
            }
        }
        .padding(.horizontal, 13)
        .padding(.top, 11)
        .padding(.bottom, 9)
    }

    /// As much of the newest three as there is room for. The newest goes last, and has the
    /// most of the room.
    @ViewBuilder
    private var turns: some View {
        ViewThatFits(in: .vertical) {
            if data.lines.count >= 3 {
                stream(3, earlier: 1, newest: 2)
                stream(3, earlier: 1, newest: 1)
            }
            if data.lines.count >= 2 {
                stream(2, earlier: 1, newest: 3)
                stream(2, earlier: 1, newest: 2)
                stream(2, earlier: 1, newest: 1)
            }
            stream(1, earlier: 1, newest: 4)
            stream(1, earlier: 1, newest: 3)
            stream(1, earlier: 1, newest: 2)
            stream(1, earlier: 1, newest: 1)
        }
    }

    private func stream(_ count: Int, earlier: Int, newest: Int) -> some View {
        let turns = Array(data.lines.suffix(count))
        return VStack(alignment: .leading, spacing: 5) {
            ForEach(turns) { line in
                let isNewest = line.id == turns.last?.id
                YapDeckTurnRow(
                    deck: deck, time: line.time.formatted(.dateTime.hour(.defaultDigits(amPM: .omitted)).minute()),
                    name: line.speaker, nameColor: deck.voice(line.tint), text: line.text, size: 14,
                    live: isNewest && data.phase.isLive, dim: !isNewest, lineLimit: isNewest ? newest : earlier
                )
                // Too long for its room, the newest gives up its middle: the last words are what
                // is being said, and the caret is after them.
                .truncationMode(isNewest ? .head : .tail)
            }
        }
    }

    /// Always there while it is paused, over what was heard before: with a line on the pane
    /// and nothing else, a call looked like a conversation that had gone quiet.
    @ViewBuilder
    private var pauseLine: some View {
        if let reason = data.pauseReason {
            Text(reason)
                .font(.yap(13.5, .semibold, relativeTo: .subheadline, limit: 1.25))
                .foregroundStyle(deck.dark ? YapDeckInk.amber : YapEditorialPalette.ochre)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .padding(.horizontal, data.isLocked ? 13 : 0)
                .accessibilityIdentifier("ambient_deck_pause_reason")
        }
    }

    private func meeting(isPaused: Bool) -> some View {
        HStack(spacing: 10) {
            YapDeckLED(deck: deck, color: isPaused ? YapDeckInk.amber : YapDeckInk.red, size: 7)
            Text(data.placeholder)
                .font(.yap(15, .medium, relativeTo: .subheadline, limit: 1.25))
                .foregroundStyle(deck.ink)
                .lineLimit(1)
            Spacer(minLength: 8)
            YapAmbientDeckClock(data: data) { clock in
                Text(clock).font(.deckMono(15)).foregroundStyle(deck.ink)
            }
        }
        .padding(.horizontal, 14)
        .frame(maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }

    private var locked: some View {
        HStack(spacing: 9) {
            Image(systemName: "lock.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(deck.ink2)
                .accessibilityHidden(true)
            Text("Words hidden by Privacy Lock")
                .font(.yap(14, relativeTo: .subheadline, limit: 1.25))
                .foregroundStyle(deck.ink2)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            if let mac = data.mac {
                YapAmbientDeckLink(mac: mac, color: deck.ink2)
            }
            YapAmbientUnlockMenu {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(deck.ink)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("ambient_deck_unlock_menu")
        }
        .padding(.leading, 14)
        .padding(.trailing, 4)
        .frame(maxHeight: .infinity)
    }

    private func macLine(_ mac: YapPairedMacLiveStatus) -> some View {
        HStack(alignment: .center, spacing: 10) {
            if let line = data.lines.last {
                Text(line.text)
                    .font(.yap(14, relativeTo: .subheadline, limit: 1.25))
                    .lineSpacing(2.5)
                    .foregroundStyle(deck.ink)
                    .lineLimit(5)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                quiet(data.placeholder)
            }
            YapAmbientDeckLink(mac: mac, color: deck.ink2)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
    }

    private func quiet(_ text: String) -> some View {
        Text(text)
            .font(.yap(14, relativeTo: .subheadline, limit: 1.25))
            .foregroundStyle(deck.ink2)
            .lineLimit(2)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The newest photo or clip of today, in the corner. It is the first row of the journal
    /// as well: this is the way to it from the top of the page.
    @ViewBuilder
    private var thumbnail: some View {
        if let moment = data.visual {
            let status = data.visualStatus(moment)
            Button {
                actions.openVisual(moment)
            } label: {
                YapDeckVisualThumb(moment: moment, width: 40, height: 40, radius: 6, showsDuration: false)
                    .yapMediaZoomSource(moment.id, group: "deck", cornerRadius: 6)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(YapDeckPressStyle())
            .accessibilityLabel("\(moment.displayLabel), \(data.visualDetail(moment)).\(status.map { " \($0)" } ?? "")")
            .accessibilityHint("Shows it")
            .accessibilityIdentifier("ambient_deck_visual")
        }
    }
}

/// The microphone's level across the foot of the pane. The one view here that hears the
/// meter, so that five readings a second redraw a strip and not the console.
private struct YapAmbientLevelStrip: View {
    let color: Color

    @ObservedObject private var meter = YapDeckMeter.shared

    var body: some View {
        YapDeckLevelBars(levels: meter.history.levels, color: color)
            .frame(maxWidth: .infinity)
    }
}

/// The way out of Privacy Lock from where it hides something: the console, and the banner
/// over the timeline.
struct YapAmbientUnlockMenu<Label: View>: View {
    @ViewBuilder var label: Label

    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        Menu {
            Button {
                model.setPrivacyLockEnabled(false)
            } label: {
                SwiftUI.Label("Turn Off Privacy Lock", systemImage: "lock.open")
            }
            Button {
                model.openSettings(.privacy)
            } label: {
                SwiftUI.Label("Privacy & Data", systemImage: "lock.shield")
            }
        } label: {
            label
        }
        .accessibilityLabel("Privacy Lock Options")
    }
}

// MARK: - Dock

/// The keys, pinned over the tab bar where a thumb is: Mark, Camera, the one that listens or
/// stops, Catch-Up, Meeting. The housing goes on under the tab bar (`yapDeckScrollBars`).
struct YapAmbientDockView: View {
    let onToast: (String) -> Void

    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var visual = YapVisualCaptureService.shared

    var body: some View {
        let shared = YapAmbientDeckModel(model: model, visual: visual, onToast: onToast)
        let deck = shared.deck
        let data = shared.data()
        let actions = shared.actions(data)
        VStack(spacing: 0) {
            YapDeckSeam(deck: deck)
            // The smaller row is for a display zoomed in to 320 pt.
            ViewThatFits(in: .horizontal) {
                row(deck, data, actions, key: 46, primary: 132)
                row(deck, data, actions, key: 36, primary: 112)
            }
            .frame(maxWidth: 560)
            .padding(.top, 9)
            .padding(.bottom, 7)
        }
        .frame(maxWidth: .infinity)
        .background(deck.chassis)
        .yapDeckSurface(deck)
        .animation(.snappy(duration: 0.22), value: data.phase)
        .animation(.snappy(duration: 0.22), value: data.mac?.state)
        .animation(.snappy(duration: 0.22), value: model.ambientDeckDevice)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ambient_dock")
    }

    private func row(
        _ deck: YapDeck, _ data: YapAmbientDeckData, _ actions: YapAmbientDeckActions, key size: CGFloat, primary: CGFloat
    ) -> some View {
        let middle = actions.keys.count / 2
        let isTE = deck.style == .teComposer
        return HStack(alignment: .top, spacing: isTE ? 6 : 0) {
            ForEach(actions.keys.prefix(middle)) { secondary(deck, $0, size: size) }
            YapAmbientPrimaryKey(deck: deck, data: data, actions: actions)
                .frame(width: primary, height: 56)
                .padding(.horizontal, isTE ? 2 : 0)
            ForEach(actions.keys.suffix(from: middle)) { secondary(deck, $0, size: size) }
        }
        .padding(.horizontal, isTE ? 10 : 4)
    }

    @ViewBuilder
    private func secondary(_ deck: YapDeck, _ key: YapDeckKey, size: CGFloat) -> some View {
        if deck.style == .teComposer {
            YapDeckPad(deck: deck, key: key, height: 56, isLegendBelow: true)
                .frame(minWidth: size, maxWidth: .infinity)
        } else {
            YapDeckRoundKey(deck: deck, key: unlit(key), size: size)
                .frame(maxWidth: .infinity)
        }
    }

    /// A round key has its lamp beside its name, and five in a row leave no room for one. The
    /// same lamp is on the key in the middle.
    private func unlit(_ key: YapDeckKey) -> YapDeckKey {
        var key = key
        key.lamp = nil
        return key
    }
}

/// Listen, Stop, or the way to the meeting that has the microphone; for the Mac on the deck,
/// Listen, Stop or Resume there. Orange while it starts something, and otherwise a neutral
/// cap that says under its name what is going on.
private struct YapAmbientPrimaryKey: View {
    let deck: YapDeck
    let data: YapAmbientDeckData
    let actions: YapAmbientDeckActions

    private enum Glyph {
        case listen, stop, resume, open
    }

    private struct Face {
        var title: String
        var glyph: Glyph
        var isOn: Bool
        var isEnabled = true
        var label: String
        var id: String
    }

    private var face: Face {
        if let mac = data.mac {
            let state = mac.state
            let isOn = state.listenAction == .stopSession
            return Face(
                title: state.listenTitle, glyph: isOn ? .stop : (state == .paused ? .resume : .listen), isOn: isOn,
                isEnabled: state.listenAction != nil && actions.pending == nil,
                label: "\(state.listenTitle) on \(mac.name)", id: "ambient_mac_toggle_button"
            )
        }
        switch data.phase {
        case .meeting:
            return Face(
                title: "Open Meeting", glyph: .open, isOn: true,
                label: "Open Live Meeting", id: "ambient_open_meeting_button")
        case .listening, .paused:
            return Face(
                title: "Stop", glyph: .stop, isOn: true,
                label: "Stop Ambient Listening", id: "ambient_toggle_button")
        case .standby:
            return Face(
                title: "Listen", glyph: .listen, isOn: false,
                label: "Start Ambient Listening", id: "ambient_toggle_button")
        }
    }

    var body: some View {
        let face = face
        let ink = face.isOn ? deck.keyInk : Color.white
        Button {
            YapHaptics.medium()
            actions.toggleListening()
        } label: {
            VStack(spacing: 3) {
                HStack(spacing: 6) {
                    glyph(face.glyph)
                    YapDeckLegend(face.title, size: 15.5, color: ink, weight: .semibold, fitted: true)
                }
                .foregroundStyle(ink)
                status(ink)
            }
            .padding(.horizontal, 11)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { cap(isOn: face.isOn) }
            .contentShape(Rectangle())
        }
        .buttonStyle(YapDeckPressStyle())
        .disabled(!face.isEnabled)
        .accessibilityLabel(face.label)
        .accessibilityValue(data.phase.isOn ? data.statusWord : "")
        .accessibilityIdentifier(face.id)
    }

    /// `● Listening 42:18`, `● Paused`, `● Recording 12:03`, `on Mac Studio`.
    @ViewBuilder
    private func status(_ ink: Color) -> some View {
        if let mac = data.mac {
            HStack(spacing: 5) {
                if data.phase.isOn { data.light(deck, size: 5) }
                YapDeckLegend("on \(mac.shortName)", size: 11.5, color: ink.opacity(0.8), fitted: true)
            }
        } else if data.phase.isOn {
            HStack(spacing: 5) {
                data.light(deck, size: 5)
                if data.phase == .paused {
                    YapDeckLegend(data.statusWord, size: 11.5, color: ink.opacity(0.8), fitted: true)
                } else {
                    YapAmbientDeckClock(data: data) { clock in
                        YapDeckLegend("\(data.statusWord) \(clock)", size: 11.5, color: ink.opacity(0.8), fitted: true)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func glyph(_ glyph: Glyph) -> some View {
        switch glyph {
        case .listen: Circle().frame(width: 8.5, height: 8.5)
        case .stop: RoundedRectangle(cornerRadius: 1.5).frame(width: 8.5, height: 8.5)
        case .resume: Image(systemName: "play.fill").font(.system(size: 9.5, weight: .bold))
        case .open: Image(systemName: "arrow.right").font(.system(size: 10, weight: .bold))
        }
    }

    /// The cap in its pocket, as wide as three keys. The orange one lies over the neutral one
    /// and fades, so that one becomes the other.
    private func cap(isOn: Bool) -> some View {
        let radius: CGFloat = deck.style == .teComposer ? 7 : 28
        let top = RoundedRectangle(cornerRadius: max(5, radius - 4), style: .continuous)
        return ZStack {
            RoundedRectangle(cornerRadius: radius, style: .continuous).fill(deck.well)
            ZStack {
                top.fill(LinearGradient(colors: [deck.keyTop, deck.keyBottom], startPoint: .top, endPoint: .bottom))
                top.fill(LinearGradient(colors: YapDeckKeyTone.orange.cap(deck), startPoint: .top, endPoint: .bottom))
                    .opacity(isOn ? 0 : 1)
                top.strokeBorder(
                    LinearGradient(colors: [Color.white.opacity(deck.dark ? 0.2 : 0.9), .clear], startPoint: .top, endPoint: .center),
                    lineWidth: 1)
            }
            .compositingGroup()
            .shadow(color: .black.opacity(deck.dark ? 0.5 : 0.18), radius: 1.5, y: 1.5)
            .padding(deck.style == .teComposer ? 3 : 4)
        }
    }
}

// MARK: - Shared Pieces

/// Which device the deck is showing, and the way to another: this iPhone and every paired
/// Mac, each with its symbol and what it is doing. Only there once a Mac is paired.
private struct YapAmbientDeckSwitcher: View {
    let deck: YapDeck
    let actions: YapAmbientDeckActions

    @EnvironmentObject private var model: YapAppModel

    private var mac: YapPairedMacLiveStatus? { model.ambientDeckMac }

    private var iPhoneState: String {
        if model.activeMeeting != nil { return model.isMeetingHeld ? "Paused" : "Recording" }
        guard model.isAmbientListening else { return "Standby" }
        return model.isAmbientPaused ? "Paused" : "Listening"
    }

    /// The lamp for a device that is not on the deck and has its microphone on: red for a
    /// meeting, orange for Ambient Listening. `nil` when every other one is quiet.
    private var elsewhere: Color? {
        let others = model.pairedMacStatuses.filter { $0.macID != mac?.macID }
        let isRecordingHere = mac != nil && iPhoneState == "Recording"
        if isRecordingHere || others.contains(where: { $0.state == .meeting }) { return YapDeckInk.red }
        let isListeningHere = mac != nil && iPhoneState == "Listening"
        return isListeningHere || others.contains(where: { $0.state == .listening }) ? YapDeckInk.orange : nil
    }

    var body: some View {
        Menu {
            Section("Show on Deck") {
                row("This iPhone", iPhoneState, "iphone", device: .thisDevice)
                ForEach(model.pairedMacStatuses) { mac in
                    row(mac.name, mac.stateLabel, mac.iconSymbolName, device: .pairedMac(mac.macID))
                }
            }
            // The menu's own check mark. The app's switch style is no use in a menu.
            .toggleStyle(.automatic)
            if let mac, mac.state.hasSession {
                Section(mac.name) {
                    let isPaused = mac.state == .paused || mac.state == .meetingPaused
                    Button {
                        actions.send(.togglePause)
                    } label: {
                        Label(isPaused ? "Resume" : "Pause", systemImage: isPaused ? "play" : "pause")
                    }
                    Button(role: .destructive) {
                        actions.send(.stopSession)
                    } label: {
                        Label("Stop", systemImage: "stop")
                    }
                }
                .disabled(actions.pending != nil)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: mac?.iconSymbolName ?? "iphone")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(deck.ink2)
                Text(mac?.shortName ?? "This iPhone")
                    .font(.deckUI(13, .medium))
                    .foregroundStyle(deck.ink)
                    .lineLimit(1)
                    .frame(maxWidth: 128, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
                if let elsewhere {
                    YapDeckLED(deck: deck, color: elsewhere, size: 5)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(deck.ink3)
            }
            .padding(.leading, 10)
            .padding(.trailing, 9)
            .frame(height: 32)
            .background(Capsule().fill(deck.tint()))
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(YapDeckPressStyle())
        .accessibilityLabel("Device: \(mac?.name ?? "This iPhone"), \(mac?.stateLabel ?? iPhoneState)")
        .accessibilityValue(elsewhere == nil ? "" : "Another device is live")
        .accessibilityHint("Switches the deck to another device")
        .accessibilityIdentifier("ambient_device_switcher")
    }

    private func row(_ name: String, _ state: String, _ symbol: String, device: YapAmbientDeckDevice) -> some View {
        Toggle(isOn: Binding(
            get: { model.ambientDeckDevice == device },
            set: { _ in
                YapHaptics.light()
                model.showOnAmbientDeck(device)
            }
        )) {
            Text(name)
            Text(state)
            Image(systemName: symbol)
        }
    }
}

/// How the Mac on the deck is reached, where this iPhone's own level would be.
private struct YapAmbientDeckLink: View {
    let mac: YapPairedMacLiveStatus
    let color: Color

    var body: some View {
        if mac.state.isReachable, let transport = mac.transport {
            Image(systemName: transport == .tailscale ? "network" : "wifi")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(color.opacity(mac.session?.isStale == true ? 0.4 : 1))
                .accessibilityLabel(mac.session?.isStale == true ? "Reconnecting" : "Over \(transport.label)")
                .accessibilityIdentifier("ambient_deck_link")
        } else if mac.state == .offline {
            Image(systemName: "wifi.slash")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(color)
                .accessibilityHidden(true)
        }
    }
}

/// The clock of what is running, kept up to date once a second.
private struct YapAmbientDeckClock<Content: View>: View {
    let data: YapAmbientDeckData
    @ViewBuilder var content: (String) -> Content

    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        TimelineView(YapDeckTick.second) { context in
            content(data.clock(at: context.date, meetingElapsed: model.meetingElapsed(at: context.date)))
        }
    }
}

/// Who said the newest line, in front of it on its strip. A long name gives way to the words.
private struct YapAmbientSpeakerName: View {
    let name: String
    let color: Color

    var body: some View {
        ViewThatFits(in: .horizontal) {
            YapDeckLegend(name, size: 13.5, color: color, weight: .semibold)
            Text(name).font(.deckUI(13.5, .semibold)).foregroundStyle(color).lineLimit(1)
        }
        .frame(maxWidth: 84, alignment: .leading)
        .fixedSize(horizontal: true, vertical: false)
    }
}
