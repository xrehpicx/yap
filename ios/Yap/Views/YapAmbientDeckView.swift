import SwiftUI
import YapCore

// The Ambient tab's deck: what Yap is hearing right now, as hardware. It is the first
// screen of the tab, in the housing chosen in Settings, and the day's timeline carries on
// under it.
//
//   Monolith Disc   the hour platter: the sweep is how far into the hour it is, the outer
//                   lamps what the microphone heard in it, the inner ones where words were
//                   written down; the newest line on a strip of black glass
//   TE Composer     a screen of black glass with the clock and the level; a grille; the
//                   newest turns and photo in a recessed pane
//   Alabaster       the halo platter with the level round its rim, the clock on a
//                   dot-matrix pill, the newest line pressed into the panel
//
// Every one of them has the same four keys: Record, Mark, Camera, Catch-Up.
//
// With a Mac paired, the deck shows and controls this iPhone or any of the Macs: the switcher
// at the head of it says which (`YapAmbientDeckSwitcher`). On a Mac, what is on the deck is
// what that Mac says of itself, and the keys are sent to it.
//
// Nothing on a deck is made up, and nothing on it is said twice. With Privacy Lock on, what
// was said is not on it.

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

    /// What the strip under the platter says when there is no line to show.
    var placeholder: String {
        if let mac { return mac.placeholder }
        if isLocked { return "Hidden by Privacy Lock" }
        switch phase {
        case .standby: return "Tap Listen and leave the iPhone out"
        case .paused: return "The microphone is in use elsewhere"
        case .meeting(isPaused: true): return "Meeting paused"
        default: return "Listening for the first words"
        }
    }

    @MainActor
    init(model: YapAppModel, visual: YapVisualCaptureService, now: Date = Date()) {
        let isLocked = model.settings.privacyLockEnabled
        self.isLocked = isLocked
        if model.activeMeeting != nil {
            phase = .meeting(isPaused: model.isMeetingPaused)
            since = model.activeMeeting?.startedAt
        } else if model.isAmbientListening {
            phase = model.speechService.isAmbientCapturePaused ? .paused : .listening
            since = model.ambientListeningSince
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

    /// What a photo's card says under its title: its caption, the first of its text, or
    /// when it was taken.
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
        moment.goesToMac && isPaired && !moment.isSyncedToMac ? "Waiting to sync" : nil
    }
}

// MARK: - Deck

/// The Ambient deck in the chosen housing.
extension YapAmbientDeckData {
    /// The status light for what the deck shows, on this iPhone or on a paired Mac.
    func light(_ deck: YapDeck, size: CGFloat = 5) -> YapDeckStatusLight {
        var isMeeting = false
        if case .meeting = phase { isMeeting = true }
        return YapDeckStatusLight(
            deck: deck, isRecording: isMeeting, isListening: !isMeeting && phase.isOn, isHeld: phase.isOn && !phase.isLive,
            isOnMac: mac != nil || streamingMac != nil, size: size
        )
    }
}

struct YapAmbientDeckView: View {
    /// The height of the screen the deck is the first of.
    let viewportHeight: CGFloat
    let onOpenVisual: (YapVisualMoment) -> Void
    let onSearch: (() -> Void)?
    let onToast: (String) -> Void
    /// How tall the deck came out, without its lip.
    let onHeight: (CGFloat) -> Void

    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var visual = YapVisualCaptureService.shared

    var body: some View {
        let deck = model.deck
        let data = model.ambientDeckMac.map { YapAmbientDeckData(mac: $0) }
            ?? YapAmbientDeckData(model: model, visual: visual)
        VStack(spacing: 0) {
            housing(deck, data)
            // Behind the housing: it reaches up under it, and must not cover the keys' names.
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
        .animation(.snappy(duration: 0.22), value: data.phase)
        .animation(.snappy(duration: 0.22), value: data.mac?.state)
        .animation(.snappy(duration: 0.22), value: model.ambientDeckDevice)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ambient_deck")
    }

    private func housing(_ deck: YapDeck, _ data: YapAmbientDeckData) -> some View {
        Group {
            switch deck.style {
            case .monolith:
                YapAmbientMonolithDeck(deck: deck, data: data, height: viewportHeight, actions: actions(data))
            case .teComposer:
                YapAmbientTEDeck(deck: deck, data: data, height: viewportHeight, actions: actions(data))
            case .alabaster:
                YapAmbientAlabasterDeck(deck: deck, data: data, height: viewportHeight, actions: actions(data))
            }
        }
        .frame(maxWidth: .infinity)
        .frame(minHeight: viewportHeight, alignment: .top)
        .background(deck.chassis)
        .yapDeckSurface(deck)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeight($0) }
    }

    private func actions(_ data: YapAmbientDeckData) -> YapAmbientDeckActions {
        if let mac = data.mac {
            return YapAmbientDeckActions(
                toggleListening: {
                    if let action = mac.state.listenAction { send(action) }
                },
                keys: keys(for: mac),
                openVisual: onOpenVisual,
                search: onSearch,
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
            search: onSearch,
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
            ),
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

    /// Record, Mark, Camera, Catch-Up: the same four on every housing.
    private func keys(_ data: YapAmbientDeckData) -> [YapDeckKey] {
        let isMeeting = model.activeMeeting != nil
        let deck = model.deck
        return [
            YapDeckKey(
                id: "ambient_rec_meeting_button",
                label: isMeeting ? "Meeting" : "Record",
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
            ),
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
            )
        ]
    }
}

struct YapAmbientDeckActions {
    var toggleListening: () -> Void
    var keys: [YapDeckKey]
    var openVisual: (YapVisualMoment) -> Void
    var search: (() -> Void)?
    /// A control for the Mac on the deck.
    var send: (YapRemoteMacActionKind) -> Void
    /// The one that is on its way.
    var pending: YapRemoteMacActionKind?
}

// MARK: - Shared Pieces

/// The row every housing starts with: which device, once there is more than one; how much
/// has been heard; Search; and Listen or Stop.
/// Only when the audio goes to a paired Mac does it say where it goes.
private struct YapAmbientDeckHeader: View {
    let deck: YapDeck
    let data: YapAmbientDeckData
    let actions: YapAmbientDeckActions

    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        HStack(spacing: 10) {
            if model.pairedMacStatuses.isEmpty {
                HStack(spacing: 6) {
                    route
                    counts(fitted: true)
                }
            } else {
                // The counts give way to the switcher: the day's own are on the timeline.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        YapAmbientDeckSwitcher(deck: deck, actions: actions)
                        route
                        counts(fitted: false)
                    }
                    HStack(spacing: 8) {
                        YapAmbientDeckSwitcher(deck: deck, actions: actions)
                        route
                    }
                }
            }
            Spacer(minLength: 4)
            if let search = actions.search {
                Button(action: search) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(deck.ink2)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(deck.tint()))
                        .frame(width: 40, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(YapDeckPressStyle())
                .accessibilityLabel("Search Timeline")
                .accessibilityIdentifier("ambient_search_button")
            }
            if let mac = data.mac {
                macKey(mac)
            } else {
                listenKey
            }
        }
        .padding(.leading, model.pairedMacStatuses.isEmpty ? 18 : 14)
        .padding(.trailing, 14)
        .frame(height: 44)
    }

    @ViewBuilder
    private var route: some View {
        if let mac = data.streamingMac {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(deck.ink2)
                .accessibilityLabel("Streaming to \(mac)")
                .accessibilityIdentifier("ambient_route")
        }
    }

    @ViewBuilder
    private func counts(fitted: Bool) -> some View {
        if let counts = data.counts {
            YapDeckLegend(counts, size: 13, color: deck.ink2, weight: .regular, fitted: fitted)
                .accessibilityIdentifier("ambient_deck_counts")
        }
    }

    /// Listen, Stop, or Open while a meeting has the microphone.
    private var listenKey: some View {
        let isMeeting: Bool = { if case .meeting = data.phase { return true } else { return false } }()
        let isOn = data.phase.isOn
        return key(
            isMeeting ? "Open" : (isOn ? "Stop" : "Listen"), isOn: isOn,
            glyph: isMeeting ? .open : (isOn ? .stop : .listen)
        )
        .accessibilityLabel(isMeeting ? "Open Live Meeting" : (isOn ? "Stop Ambient Listening" : "Start Ambient Listening"))
        .accessibilityIdentifier(isMeeting ? "ambient_open_meeting_button" : "ambient_toggle_button")
    }

    /// Listen, Stop or Resume, for the Mac on the deck.
    private func macKey(_ mac: YapPairedMacLiveStatus) -> some View {
        let state = mac.state
        let isOn = state.listenAction == .stopSession
        return key(
            state.listenTitle, isOn: isOn,
            glyph: isOn ? .stop : (state == .paused ? .resume : .listen)
        )
        .disabled(state.listenAction == nil || actions.pending != nil)
        .accessibilityLabel("\(state.listenTitle) on \(mac.name)")
        .accessibilityIdentifier("ambient_mac_toggle_button")
    }

    private enum KeyGlyph {
        case listen, stop, resume, open
    }

    private func key(_ title: String, isOn: Bool, glyph: KeyGlyph) -> some View {
        Button {
            YapHaptics.light()
            actions.toggleListening()
        } label: {
            HStack(spacing: 6) {
                switch glyph {
                case .listen: Circle().frame(width: 7.5, height: 7.5)
                case .stop: RoundedRectangle(cornerRadius: 1.5).frame(width: 7.5, height: 7.5)
                case .resume: Image(systemName: "play.fill").font(.system(size: 8, weight: .bold))
                case .open: Image(systemName: "arrow.right").font(.system(size: 9, weight: .bold))
                }
                YapDeckLegend(title, size: 13, color: isOn ? deck.keyInk : .white, weight: .semibold)
            }
            .foregroundStyle(isOn ? deck.keyInk : .white)
            .padding(.horizontal, 13)
            .frame(height: 32)
            .background(
                Capsule().fill(
                    isOn
                        ? LinearGradient(colors: [deck.keyTop, deck.keyBottom], startPoint: .top, endPoint: .bottom)
                        : LinearGradient(colors: YapDeckKeyTone.orange.cap(deck), startPoint: .top, endPoint: .bottom))
            )
            .overlay(
                Capsule().strokeBorder(
                    LinearGradient(colors: [Color.white.opacity(deck.dark ? 0.2 : 0.9), .clear], startPoint: .top, endPoint: .center),
                    lineWidth: 1)
            )
            .shadow(color: .black.opacity(deck.dark ? 0.5 : 0.16), radius: 1.5, y: 1.5)
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(YapDeckPressStyle())
    }
}

/// Which device the deck is showing, and the way to another: this iPhone and every paired
/// Mac, each with its symbol and what it is doing. Only there once a Mac is paired.
private struct YapAmbientDeckSwitcher: View {
    let deck: YapDeck
    let actions: YapAmbientDeckActions

    @EnvironmentObject private var model: YapAppModel

    private var mac: YapPairedMacLiveStatus? { model.ambientDeckMac }

    private var iPhoneState: String {
        if model.activeMeeting != nil { return model.isMeetingPaused ? "Paused" : "Recording" }
        guard model.isAmbientListening else { return "Standby" }
        return model.speechService.isAmbientCapturePaused ? "Paused" : "Listening"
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

/// The newest photo or clip, as a card that opens it.
private struct YapAmbientVisualButton: View {
    let deck: YapDeck
    let data: YapAmbientDeckData
    let moment: YapVisualMoment
    let open: (YapVisualMoment) -> Void

    var body: some View {
        let status = data.visualStatus(moment)
        Button {
            open(moment)
        } label: {
            YapDeckVisualCard(deck: deck, moment: moment, detail: data.visualDetail(moment), status: status)
        }
        .buttonStyle(YapDeckPressStyle())
        .accessibilityLabel("\(moment.displayLabel), \(data.visualDetail(moment)).\(status.map { " \($0)" } ?? "")")
        .accessibilityHint("Shows it")
        .accessibilityIdentifier("ambient_deck_visual")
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

// MARK: - C · Monolith Disc

private struct YapAmbientMonolithDeck: View {
    let deck: YapDeck
    let data: YapAmbientDeckData
    let height: CGFloat
    let actions: YapAmbientDeckActions

    @ObservedObject private var meter = YapDeckMeter.shared
    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        // The platter takes what the rest leaves it, between a size that still reads and
        // the size it was drawn at.
        let fixed: CGFloat = data.visual == nil ? 262 : 346
        let platter = min(332, max(196, height - fixed))
        VStack(spacing: 0) {
            YapAmbientDeckHeader(deck: deck, data: data, actions: actions)
            TimelineView(.periodic(from: .now, by: 5)) { context in
                YapDeckMonoPlatter(
                    deck: deck,
                    size: platter,
                    // The hour platter: how far into the hour it is.
                    sweep: data.phase.isOn ? YapDeckHourRing.sweep(at: context.date) : 0,
                    hub: platter * 106 / 324,
                    outer: data.phase.isOn && data.mac == nil ? meter.hour.buckets : [],
                    inner: data.phase.isOn ? wordsHeard(at: context.date) : []
                ) {
                    VStack(spacing: 4) {
                        if data.phase.isOn {
                            data.light(deck, size: 5)
                        }
                        YapDeckLegend(data.statusWord, size: platter > 260 ? 13 : 11, color: YapDeckInk.keyInkDark, weight: .semibold)
                        if data.phase.isOn {
                            YapAmbientDeckClock(data: data) { clock in
                                YapDeckLegend(clock, size: platter > 260 ? 13 : 11, color: Color(hex: 0x5A5A58), weight: .regular)
                            }
                        }
                    }
                }
            }
            .padding(.top, 4)
            // The engraving is not read out letter by letter: the platter says what it is doing.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(data.statusWord)
            .accessibilityIdentifier("ambient_deck_platter")
            Spacer(minLength: 12)
            YapDeckSeam(deck: deck)
            YapDeckOLED(radius: 10) {
                HStack(spacing: 9) {
                    if let line = data.lines.last {
                        if !line.speaker.isEmpty {
                            YapAmbientSpeakerName(name: line.speaker, color: line.tint.textOnCharcoal.color)
                        }
                        YapDeckTicker(text: line.text, font: .deckUI(14), color: YapDeckInk.glass)
                            .frame(maxWidth: .infinity)
                    } else {
                        Text(data.placeholder)
                            .font(.deckUI(13.5))
                            .foregroundStyle(YapDeckInk.glass.opacity(0.62))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if data.phase.isLive {
                        Rectangle().fill(YapDeckInk.orange).frame(width: 6, height: 13)
                    }
                    if let mac = data.mac {
                        YapAmbientDeckLink(mac: mac, color: YapDeckInk.glass.opacity(0.62))
                    } else {
                        YapDeckLevelBars(levels: data.showsLevel ? meter.history.levels : [], color: YapDeckInk.glass)
                            .frame(width: 58, height: 20)
                    }
                }
                .padding(.horizontal, 14)
                .frame(maxHeight: .infinity)
            }
            .frame(height: 46)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .accessibilityIdentifier("ambient_deck_live_line")
            if let moment = data.visual {
                YapAmbientVisualButton(deck: deck, data: data, moment: moment, open: actions.openVisual)
                    .padding(.horizontal, 16)
                    .padding(.top, 9)
            }
            Spacer(minLength: 12)
            YapDeckSeam(deck: deck)
            YapDeckKeyRow(deck: deck, keys: actions.keys)
                .padding(.top, 12)
                .padding(.bottom, 12)
        }
    }

    /// The inner ring: where in this hour a turn was written down.
    private func wordsHeard(at now: Date) -> [Double] {
        guard !data.isLocked, data.mac == nil else { return [] }
        var lamps = YapDeckHourRing(lamps: 72)
        let topOfHour = now.addingTimeInterval(-YapDeckHourRing.sweep(at: now) / 360 * 3_600)
        for turn in model.turns.reversed() {
            guard turn.timestamp >= topOfHour else { break }
            if turn.timestamp <= now {
                lamps.record(level: 1, at: turn.timestamp)
            }
        }
        return lamps.buckets
    }
}

// MARK: - A · TE Composer

private struct YapAmbientTEDeck: View {
    let deck: YapDeck
    let data: YapAmbientDeckData
    let height: CGFloat
    let actions: YapAmbientDeckActions

    @ObservedObject private var meter = YapDeckMeter.shared

    var body: some View {
        VStack(spacing: 0) {
            YapAmbientDeckHeader(deck: deck, data: data, actions: actions)
            YapDeckOLED(radius: 18) { self.screen }
                .frame(height: 124)
                .padding(.horizontal, 14)
                .padding(.top, 2)
            YapDeckGrille(deck: deck)
                .frame(height: 30)
                .padding(.horizontal, 18)
                .padding(.top, 12)
            YapDeckSeam(deck: deck).padding(.top, 12)
            pane
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: 96, maxHeight: .infinity, alignment: .topLeading)
                .background(deck.panel)
                .clipped()
            YapDeckSeam(deck: deck)
            YapDeckKeyRow(deck: deck, keys: actions.keys)
                .padding(.top, 10)
                .padding(.bottom, 10)
        }
        // One screen and no more: the keys are always in reach, and the pane shows what
        // fits over them. Only an iPhone too short for the parts themselves scrolls.
        .frame(height: max(height, 470))
    }

    /// The clock and the level. The words are in the pane under it.
    private var screen: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                if data.phase.isOn {
                    data.light(deck)
                }
                YapDeckLegend(data.statusWord, size: 13, color: YapDeckInk.glass.opacity(0.72))
                    .accessibilityIdentifier("ambient_deck_status")
                if let mac = data.mac {
                    Spacer(minLength: 0)
                    YapAmbientDeckLink(mac: mac, color: YapDeckInk.glass.opacity(0.62))
                }
            }
            Spacer(minLength: 0)
            HStack(alignment: .center, spacing: 18) {
                YapAmbientDeckClock(data: data) { clock in
                    Text(clock)
                        .font(.system(size: 56, weight: .light).monospacedDigit())
                        .foregroundStyle(YapDeckInk.glass)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .accessibilityIdentifier("ambient_deck_clock")
                }
                .layoutPriority(1)
                if data.mac == nil {
                    YapDeckLevelBars(levels: data.showsLevel ? meter.history.levels : [], color: YapDeckInk.glass, barWidth: 2.5, gap: 2.5)
                        .frame(height: 46)
                        .frame(minWidth: 80)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 15)
        .padding(.bottom, 10)
    }

    /// The newest turns and the newest photo, in the order they came.
    @ViewBuilder
    private var pane: some View {
        if data.lines.isEmpty, data.visual == nil {
            Text(data.placeholder)
                .font(.yap(14, relativeTo: .subheadline, limit: 1.25))
                .foregroundStyle(deck.ink2)
                .fixedSize(horizontal: false, vertical: true)
        } else if data.mac != nil, let line = data.lines.last {
            // A Mac sends its latest line, and not who said it or when.
            Text(line.text)
                .font(.yap(15, relativeTo: .subheadline, limit: 1.25))
                .foregroundStyle(deck.ink)
                .lineSpacing(2.5)
                .lineLimit(5)
                .accessibilityIdentifier("ambient_deck_live_line")
        } else {
            // As much of it as there is room for: the newest turn goes last.
            ViewThatFits(in: .vertical) {
                stream(turns: 6, lines: 4)
                stream(turns: 5, lines: 4)
                stream(turns: 4, lines: 4)
                stream(turns: 3, lines: 4)
                stream(turns: 3, lines: 3)
                stream(turns: 2, lines: 3)
                stream(turns: 2, lines: 2)
                stream(turns: 1, lines: 3)
                stream(turns: 1, lines: 2)
                stream(turns: 1, lines: 1)
            }
            .accessibilityIdentifier("ambient_deck_live_line")
        }
    }

    private func stream(turns count: Int, lines: Int) -> some View {
        let turns = Array(data.lines.suffix(count))
        return VStack(alignment: .leading, spacing: 11) {
            ForEach(turns) { line in
                if let moment = data.visual, isFirst(line, after: moment, in: turns) {
                    visualRow(moment)
                }
                YapDeckTurnRow(
                    deck: deck, time: line.time.formatted(.dateTime.hour(.defaultDigits(amPM: .omitted)).minute()),
                    name: line.speaker, nameColor: deck.voice(line.tint), text: line.text, lineLimit: lines
                )
            }
            if let moment = data.visual, turns.allSatisfy({ $0.time <= moment.capturedAt }) {
                visualRow(moment)
            }
        }
    }

    /// `line` is the first of the turns shown that was said after the photo was taken.
    private func isFirst(_ line: YapAmbientDeckData.Line, after moment: YapVisualMoment, in turns: [YapAmbientDeckData.Line]) -> Bool {
        turns.first { $0.time > moment.capturedAt }?.id == line.id
    }

    private func visualRow(_ moment: YapVisualMoment) -> some View {
        HStack(alignment: .top, spacing: 8) {
            YapDeckTimeStamp(
                deck: deck,
                time: moment.capturedAt.formatted(.dateTime.hour(.defaultDigits(amPM: .omitted)).minute())
            )
            .padding(.top, 5)
            YapAmbientVisualButton(deck: deck, data: data, moment: moment, open: actions.openVisual)
        }
    }
}

// MARK: - B · Alabaster

private struct YapAmbientAlabasterDeck: View {
    let deck: YapDeck
    let data: YapAmbientDeckData
    let height: CGFloat
    let actions: YapAmbientDeckActions

    @ObservedObject private var meter = YapDeckMeter.shared

    var body: some View {
        let fixed: CGFloat = data.visual == nil ? 284 : 368
        let disc = min(300, max(132, height - fixed))
        ZStack(alignment: .top) {
            // The white panel the lower half is moulded from begins behind the platter.
            YapDeckAlabasterPanel(footRadius: 20).padding(.top, 44 + disc * 0.76)
            VStack(spacing: 0) {
                YapAmbientDeckHeader(deck: deck, data: data, actions: actions)
                YapDeckHaloDisc(
                    deck: deck, size: disc, label: data.statusWord,
                    levels: data.showsLevel ? meter.history.bars(112) : [],
                    isLive: data.phase.isLive
                ) {
                    YapDeckHaloPin()
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(data.statusWord)
                YapAmbientDeckClock(data: data) { clock in
                    YapDeckRecessedPill(text: clock, pitch: 3, height: 48)
                }
                .padding(.top, 8)
                .accessibilityIdentifier("ambient_deck_clock")
                liveLine
                    .padding(.horizontal, 22)
                    .padding(.top, 14)
                if let moment = data.visual {
                    YapAmbientVisualButton(deck: deck, data: data, moment: moment, open: actions.openVisual)
                        .padding(.horizontal, 22)
                        .padding(.top, 9)
                }
                Spacer(minLength: 14)
                YapDeckKeyRow(deck: deck, keys: actions.keys)
                    .padding(.bottom, 12)
            }
        }
    }

    /// The newest line, on a strip pressed into the panel.
    private var liveLine: some View {
        HStack(spacing: 9) {
            if let line = data.lines.last {
                if !line.speaker.isEmpty {
                    YapAmbientSpeakerName(name: line.speaker, color: deck.voice(line.tint))
                }
                YapDeckTicker(text: line.text, font: .deckUI(14.5), color: deck.ink)
                    .frame(maxWidth: .infinity)
            } else {
                Text(data.placeholder)
                    .font(.deckUI(13.5))
                    .foregroundStyle(deck.ink2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if data.phase.isLive {
                Rectangle().fill(YapDeckInk.orange).frame(width: 6, height: 13)
            }
            if let mac = data.mac {
                YapAmbientDeckLink(mac: mac, color: deck.ink2)
            }
        }
        .padding(.horizontal, 13)
        .frame(height: 42)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.black.opacity(0.045)))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    LinearGradient(colors: [Color.black.opacity(0.12), Color.white], startPoint: .top, endPoint: .bottom),
                    lineWidth: 0.75)
        )
        .accessibilityIdentifier("ambient_deck_live_line")
    }
}
