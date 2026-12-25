import SwiftUI
import YapCore
import YapMesh

private struct YapTakesLinkedPlaceKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// The meeting's page is the one a link opens (`YapAppModel.linkedPlace`).
    var yapTakesLinkedPlace: Bool {
        get { self[YapTakesLinkedPlaceKey.self] }
        set { self[YapTakesLinkedPlaceKey.self] = newValue }
    }
}

/// One meeting, wherever it was recorded: opened from the Meetings list, from Vibes, and
/// from a meeting's row on the Ambient timeline.
///
///   Deck       for a conversation with a transcript or kept audio: the scrub platter in
///              the housing chosen in Settings, with its marks and photos round the rim,
///              the turn under the playhead, and Play, 15s each way, Mark, Share
///              (`YapPlaybackDeckView`). The cover, the title and the day are at its top
///   Crown      otherwise: the cover washed across the top, behind the navigation bar
///   Hero       otherwise: the sleeve in the middle, the title under it (tap it to change
///              it), when and how long, how it felt, and three things to do with it
///   Speakers   who spoke and how much of it was theirs; a name can be given to each
///   Mood       the mood ribbon over the meeting's length, and the sounds heard
///   Brief · Transcript · Moments & Notes
///
/// Three things on it are Yap's own drawing: the cover (sleeve and crown), the bar that
/// shares the talking out, and the mood ribbon. Everything else is what iOS gives: the
/// segmented control, bordered and glass buttons, grouped cards with dividers, a search
/// field and menus, alerts and sheets, and the system's text styles.
///
/// A meeting recorded here has its transcript, marks and photos. One from the Mac has what
/// the Mac sent with its Vibes: the summary, the highlights and the moods. While the Mac is in
/// reach, or once it was listened to here, it has its transcript and its sound too
/// (`YapMacMeetingPage`).
struct MeetingDetailView: View {
    let meetingID: String
    /// The line to open the transcript at, for one that was searched for.
    var focusTurn: UUID?

    @Environment(\.yapTakesLinkedPlace) private var takesLinkedPlace
    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var library: YapEditorialLibraryModel
    @ObservedObject private var visual = YapVisualCaptureService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    enum Tab: String, CaseIterable, Identifiable {
        case brief = "Brief"
        case transcript = "Transcript"
        case moments = "Moments & Notes"

        var id: String { rawValue }
    }

    @State private var tab: Tab = .brief
    @State private var titleDraft = ""
    @FocusState private var titleFocused: Bool
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    /// Which of the search's matches the arrows are on.
    @State private var matchIndex = 0
    /// The turn a mark or a brief line led to: it gets the rail until another is chosen.
    @State private var focusedTurn: UUID?
    @State private var notesDraft = ""
    @FocusState private var notesFocused: Bool
    /// The notes on screen are this meeting's, and may be saved over what is stored.
    @State private var notesLoaded = false
    @State private var saveNotesTask: Task<Void, Never>?
    @State private var viewing: YapVisualMoment?
    @State private var isConfirmingDelete = false
    @State private var toast: String?
    /// The speaker whose turns are the only ones shown, as `YapSpeakerPalette.normalized`.
    @State private var speakerFilter: String?
    /// The speaker being given a name, as they are called now.
    @State private var renamingSpeaker: String?
    @State private var speakerNameDraft = ""
    @State private var isShowingCover = false
    /// The page has been at `focusTurn`. Coming back to it, it stays where it was left.
    @State private var hasShownFocusTurn = false
    /// The Speaker Separation pack is on this iPhone. Looked up when the page appears.
    @State private var hasSpeakerModel = false
    /// Plays the conversation and keeps the playhead. Held, not observed: only the deck
    /// is redrawn as the playhead moves, not the whole page.
    @State private var playback = YapMeetingPlayback()
    /// The five seconds of a picked turn, at the ear.
    @StateObject private var earTape = YapEarTape()
    @State private var openedAt = Date()
    /// On its way to the turn a card of Makima's led to.
    @State private var tapeJump: Task<Void, Never>?
    /// What a paired Mac does for this meeting.
    @StateObject private var studio = YapMacStudio()
    /// Offers this meeting, at the playhead, to the user's Mac (Handoff).
    @State private var handoff = YapPlaybackHandoffPublisher()
    /// The sound and transcript of a meeting from the Mac.
    @StateObject private var macPage = YapMacMeetingPage()
    /// The deck is scrolled away, and the player is docked over the end of the page.
    @State private var isDeckAway = false
    /// The rows of the transcript on screen. Held, not observed.
    @State private var onScreen = YapRowsOnScreen()
    /// The conversation has audio on this iPhone. Looked up when the page appears.
    @State private var hasAudio = false
    /// The title as it was when somebody began to edit it.
    @State private var titleBeforeEditing: String?
    /// Something was typed in it since then.
    @State private var titleTyped = false
    /// Return was pressed in it.
    @State private var titleSubmitted = false

    private var isPrivacyLocked: Bool {
        model.settings.privacyLockEnabled
    }

    var body: some View {
        let entry = library.entry(meetingID).map { macPage.filled($0, isPrivacyLocked: isPrivacyLocked) }
        Group {
            if let entry, !entry.isLocked {
                page(entry)
            } else if entry != nil {
                // Locked while it was open: nothing of it stays on screen.
                ContentUnavailableView(
                    "Locked Moment",
                    systemImage: "lock.fill",
                    description: Text("This moment is kept private.")
                )
                .yapEditorialCanvas()
            } else {
                ContentUnavailableView(
                    "No Longer Here",
                    systemImage: "waveform",
                    description: Text("This meeting is not on this iPhone any more.")
                )
                .yapEditorialCanvas()
            }
        }
        .navigationTitle(entry?.isAmbient == true ? "Moment" : "Meeting")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meeting_detail")
    }

    // MARK: - Handoff

    /// The meeting another device may pick up, or `nil`: Privacy Lock is on, a paired Mac
    /// keeps the moment locked, or it is still being recorded.
    private func handoffID(_ entry: YapMeetingLibraryEntry) -> String? {
        isPrivacyLocked || entry.isLocked || entry.isRecording ? nil : entry.id
    }

    private func offerHandoff(_ entryID: String?) {
        handoff.offer(entryID: entryID, positions: playback.$position, playing: playback.$isPlaying)
    }

    // MARK: - Page

    /// Whether this conversation has a deck: it has something to scrub through (a
    /// transcript, or audio), it is not being recorded right now, and Privacy Lock is off.
    /// Under the lock nothing that was said is on the page, the playhead's turn included.
    private func showsDeck(_ entry: YapMeetingLibraryEntry) -> Bool {
        !isPrivacyLocked && entry.canBePlayedBack(hasSound: hasAudio || macPage.hasSound(of: entry))
    }

    private func pageLayout(_ entry: YapMeetingLibraryEntry) -> some View {
        let tints = YapSpeakerPalette.tints(for: entry.speakers)
        let palette = coverPalette(entry)
        let showsDeck = showsDeck(entry)
        let hardware = model.deck
        return ScrollViewReader { scroller in
            GeometryReader { viewport in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20, pinnedViews: [.sectionHeaders]) {
                    if showsDeck {
                        playbackDeck(entry, tints: tints, deck: hardware, width: viewport.size.width)
                            .yapDeckPullDown(hardware)
                            .padding(.horizontal, -YapEditorialPalette.margin)
                            .padding(.top, -6)
                        actions(entry)
                            .frame(maxWidth: .infinity)
                    } else {
                        hero(entry, palette: palette)
                    }
                    if !showsDeck, !isPrivacyLocked, YapMacMeetingPage.canStream(entry) {
                        YapMacMeetingStatusLine(page: macPage, playback: playback)
                            .frame(maxWidth: .infinity)
                    }
                    if !isPrivacyLocked {
                        speakersCard(entry, tints: tints, palette: palette, scroller: scroller)
                    }
                    deck(entry, palette: palette)

                    if isPrivacyLocked {
                        Label("What was said is hidden while Privacy Lock is on: the brief, the transcript, who spoke and the notes.", systemImage: "lock.fill")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .meetingCard()
                            .accessibilityIdentifier("meeting_detail_locked_note")
                    } else {
                        // The three tabs stay under the bar while what they show scrolls.
                        Section {
                            switch tab {
                            case .brief:
                                MeetingBriefSection(entry: entry, photos: photos(of: entry), viewing: $viewing) { turn in
                                    jump(to: turn, scroller: scroller)
                                }
                            case .transcript:
                                transcript(entry, tints: tints, scroller: scroller)
                            case .moments:
                                momentsAndNotes(entry, scroller: scroller)
                            }
                        } header: {
                            tabBar
                        }
                    }
                }
                .padding(.horizontal, YapEditorialPalette.margin)
                .padding(.top, 6)
            }
            .yapFloatingBarClearance()
            .coordinateSpace(name: Self.scrollSpace)
            .scrollDismissesKeyboard(.interactively)
            }
            .onChange(of: model.tapeDestination, initial: true) { _, citation in
                if citation?.session == entry.id { play(from: citation, of: entry, scroller: scroller) }
            }
            .task { await showFocusTurn(of: entry, scroller: scroller) }
        }
        .background(alignment: .top) {
            ZStack(alignment: .top) {
                YapEditorialPalette.canvas
                if !showsDeck {
                    YapCoverCrownBackdrop(meeting: entry, height: 470)
                }
            }
            .ignoresSafeArea()
        }
        .modifier(MeetingDeckBars(deck: showsDeck ? hardware : nil))
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                // While something is being typed, the way to finish; otherwise the menu.
                if titleFocused || searchFocused || notesFocused {
                    Button("Done") {
                        titleFocused = false
                        searchFocused = false
                        notesFocused = false
                    }
                    .fontWeight(.semibold)
                    .accessibilityIdentifier("meeting_detail_done")
                } else {
                    menu(entry)
                }
            }
        }
    }

    /// The page, with what is shown over it.
    private func pageWithSheets(_ entry: YapMeetingLibraryEntry) -> some View {
        pageLayout(entry)
        .overlay(alignment: .top) {
            if let toast {
                YapEditorialToast(message: toast)
                    .padding(.top, 6)
            }
        }
        .animation(.snappy(duration: 0.2), value: toast)
        .overlay(alignment: .bottom) { YapEarTapeHint(tape: earTape) }
        .sheet(item: $studio.cleanVoice, onDismiss: { studio.discardVoice() }) { YapCleanVoiceSheet(voice: $0) }
        .yapMediaViewer($viewing.viewerRequest("meeting") { photo in
            photo.meetingId.map { .meeting($0) } ?? .single(photo.id)
        }, model: model)
        .sheet(isPresented: $isShowingCover) {
            MeetingCoverSheet(meetingID: entry.id)
                .environmentObject(model)
                .environmentObject(library)
        }
        .confirmationDialog("Delete Meeting?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button("Delete Meeting", role: .destructive) {
                model.deleteMeeting(id: entry.id)
                dismiss()
            }
        } message: {
            Text("The meeting, its audio, transcript, marked moments and cover are removed from this iPhone. This can't be undone.")
        }
        .alert("Rename Speaker", isPresented: isRenamingSpeaker) {
            TextField("Name", text: $speakerNameDraft)
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
            Button("Cancel", role: .cancel) {
                renamingSpeaker = nil
            }
            Button("Save") {
                commitSpeakerName(entry)
            }
        } message: {
            Text("Every turn of \(renamingSpeaker ?? "this speaker") in this meeting gets the new name.")
        }
    }

    /// The page, kept in step with the meeting and with Privacy Lock.
    private func page(_ entry: YapMeetingLibraryEntry) -> some View {
        pageWithSheets(entry)
        .safeAreaInset(edge: .bottom) {
            if isDeckAway, tab == .transcript, !searchFocused, showsDeck(entry) {
                dockedPlayer(entry)
            }
        }
        // Over the end of the page, where it is seen without scrolling past the deck.
        .safeAreaInset(edge: .bottom) {
            if !isPrivacyLocked, let session = entry.session {
                YapMeetingNewVoicesLine(people: model.people, session: session)
                    .padding(.horizontal, YapEditorialPalette.margin)
                    .padding(.bottom, 8)
            }
        }
        .onAppear {
            // Coming back from a photo's sheet must not put the stored notes over what
            // was typed a moment ago.
            if !titleFocused { titleDraft = entry.title }
            if !notesLoaded { loadNotes(entry) }
            hasSpeakerModel = YapMobileDiarizer.isNeuralInstalled
            library.prepareCover(for: entry.id)
            hasAudio = entry.session.map { YapMeetingAudioRecorder.stored(for: $0.id) != nil } ?? false
            // It plays through whatever audio session is there while Yap is listening.
            playback.isMicrophoneInUse = { YapVisualCaptureService.shared.isMicrophoneInUse }
            playback.deactivateAudioSession = { [speech = model.speechService] in speech.releaseAudioSession($0) }
            earTape.gate = { [model] in model.pureYapGate }
            earTape.isMicrophoneInUse = { YapVisualCaptureService.shared.isMicrophoneInUse }
            earTape.releaseAudioSession = { [speech = model.speechService] in speech.releaseAudioSession($0) }
            offerHandoff(handoffID(entry))
            macPage.open(entry, model)
            model.nameMeetingIfNeeded(id: entry.id)
        }
        .onChange(of: handoffID(entry)) { _, id in
            offerHandoff(id)
        }
        // Another iPhone's meeting was picked up here. Yap for iPhone opens no meeting for it,
        // and starts nothing: what is playing on this page stops, as it does on the Mac.
        .onContinueUserActivity(YapPlaybackHandoff.activityType) { _ in
            playback.pause()
        }
        // A turn picked while nothing plays can be heard by lifting the iPhone.
        // Not the one the page opens at, and not each one a finger on the platter goes past.
        .task(id: focusedTurn) {
            guard let turn = focusedTurn, Date().timeIntervalSince(openedAt) > 1 else { return }
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, !playback.isPlaying, let meeting = entry.session?.id else { return }
            earTape.pick(turn: turn, of: entry.turns, meeting: meeting)
        }
        .onReceive(playback.$isPlaying) { if $0 { earTape.letGo() } }
        .onChange(of: entry.title) { _, title in
            if !titleFocused { titleDraft = title }
        }
        .onChange(of: titleFocused) { _, focused in
            if focused {
                titleBeforeEditing = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                commitTitle(entry)
                titleTyped = false
                titleSubmitted = false
            }
        }
        .onChange(of: isPrivacyLocked) { _, locked in
            // The lock takes the notes off the screen; unlocked, they are read again.
            if locked {
                // Nothing that was said is played while the lock is on, nor handed over.
                tapeJump?.cancel()
                playback.unload()
                handoff.withdraw()
                macPage.close()
                earTape.letGo()
                studio.cancel()
                // What was typed a moment ago is saved before it is taken off the screen.
                saveNotesTask?.cancel()
                if notesLoaded {
                    model.setMeetingNotes(id: entry.id, notesDraft)
                }
                notesLoaded = false
                notesDraft = ""
                // Nor does anything else that names a speaker or quotes one stay up.
                speakerFilter = nil
                renamingSpeaker = nil
                speakerNameDraft = ""
                query = ""
                focusedTurn = nil
                viewing = nil
            } else {
                macPage.open(entry, model)
            }
        }
        // The Mac locked or deleted it, or recorded over it: nothing of what was there plays on.
        .onChange(of: macPage.recording) { _, recording in
            if recording == nil {
                if entry.source == .mac { playback.unload() }
            } else if let stream = macPage.stream {
                playback.load(stream: stream)
            }
        }
        .onChange(of: entry.notes) { _, _ in
            if !notesLoaded { loadNotes(entry) }
        }
        .onChange(of: entry.speakers) { _, speakers in
            // The speaker being shown alone was renamed, or joined to another.
            if let speakerFilter, !speakers.contains(where: { YapSpeakerPalette.normalized($0) == speakerFilter }) {
                self.speakerFilter = nil
            }
        }
        .onDisappear {
            tapeJump?.cancel()
            saveNotesTask?.cancel()
            saveNotes(entry.id)
            earTape.letGo()
            studio.cancel()
            handoff.withdraw()
            playback.stop()
            macPage.close()
            // A page with nothing to play did not take it.
            if takesLinkedPlace, let place = model.linkedPlace, place.meetingID == entry.session?.id { model.linkedPlace = nil }
        }
    }

    private static let scrollSpace = "meeting-detail-scroll"

    // MARK: - Playback Deck

    /// The scrub platter and everything round it, from edge to edge at the top of the page.
    private func playbackDeck(
        _ entry: YapMeetingLibraryEntry, tints: [String: YapSpeakerTint], deck: YapDeck, width: CGFloat
    ) -> some View {
        let data = deckData(entry, tints: tints)
        // A meeting recorded here can be marked where the playhead is.
        let canMark = entry.session != nil && !entry.isRecording
        return YapPlaybackDeckView(
            deck: deck,
            data: data,
            playback: playback,
            actions: YapPlaybackDeckActions(
                openVisual: { viewing = $0 },
                mark: canMark ? { position in
                    if model.markMeeting(id: entry.id, atOffset: position) != nil {
                        show("Marked \(YapCameraReadout.clock(position))")
                    }
                } : nil,
                shareText: shareText(entry),
                // The turn under the playhead gets the rail in the transcript below.
                activeTurn: { focusedTurn = $0 }
            ),
            width: width,
            macPage: YapMacMeetingPage.canStream(entry) ? macPage : nil
        ) {
            deckHeader(entry, deck: deck)
        }
        .onAppear {
            isDeckAway = false
            load(entry, data)
            playback.turns = data.timeline.turns
            goToLinkedPlace(entry)
        }
        .onDisappear { isDeckAway = true }
        // The page was open already.
        .onChange(of: model.linkedPlace) { goToLinkedPlace(entry) }
        .onChange(of: data.timeline.turns) { _, turns in
            playback.turns = turns
        }
        .onChange(of: data.timeline.span) { load(entry, data) }
    }

    private func deckData(_ entry: YapMeetingLibraryEntry, tints: [String: YapSpeakerTint]) -> YapPlaybackDeckData {
        YapPlaybackDeckData(
            entry: entry, tints: tints, visuals: photos(of: entry), marks: marks(of: entry),
            ends: entry.source == .mac ? macPage.ends : [:])
    }

    /// Gets what plays ready: this iPhone's own recording, or the Mac's a piece at a time.
    private func load(_ entry: YapMeetingLibraryEntry, _ data: YapPlaybackDeckData) {
        if YapMacMeetingPage.canStream(entry), let stream = macPage.stream, macPage.recording != nil {
            playback.load(stream: stream)
        } else {
            playback.load(meeting: entry.session?.id, startedAt: data.start, span: data.timeline.span)
        }
    }

    private func dockedPlayer(_ entry: YapMeetingLibraryEntry) -> some View {
        YapDockedTrackPlayer(data: deckData(entry, tints: YapSpeakerPalette.tints(for: entry.speakers)), playback: playback) {
            focusedTurn = $0
        }
            .padding(.horizontal, YapEditorialPalette.margin)
            .padding(.bottom, 8)
            .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    /// Puts the playhead where a link asked for (`yap://meeting/<uuid>?t=<seconds>`). Only on the
    /// Meetings tab, where the link leads: another tab may have the same meeting open.
    private func goToLinkedPlace(_ entry: YapMeetingLibraryEntry) {
        guard takesLinkedPlace, let place = model.linkedPlace, let seconds = place.seconds,
              place.meetingID == entry.session?.id else { return }
        model.linkedPlace = nil
        playback.seek(to: Double(seconds))
    }

    /// The conversation's title block at the top of the deck: its cover as a small sleeve,
    /// the title (tap it to change it), when it was and how many spoke. How long it is, the
    /// timecode says, and how it felt has a card of its own further down.
    private func deckHeader(_ entry: YapMeetingLibraryEntry, deck: YapDeck) -> some View {
        HStack(alignment: .center, spacing: 12) {
            coverButton(entry, style: .crispThumb)

            VStack(alignment: .leading, spacing: 3) {
                titleField
                    .font(.headline)
                    .foregroundStyle(deck.ink)
                    .lineLimit(1...2)
                Text(deckMeta(entry))
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(deck.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("meeting_detail_meta")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    /// "Today, 2:15 PM · 3 speakers". A meeting that was never named has the time in its
    /// title already.
    private func deckMeta(_ entry: YapMeetingLibraryEntry) -> String {
        let day = YapMeetingLibrary.dayLabel(YapVibesDates.dayKey(for: entry.startedAt, calendar: .current))
        let time = entry.startedAt.formatted(date: .omitted, time: .shortened)
        var parts = [entry.title.contains(time) ? day : "\(day), \(time)"]
        if entry.speakerCount > 0 { parts.append(YapEditorialFormat.count(entry.speakerCount, "speaker")) }
        if entry.source == .mac { parts.append("From Mac") }
        if let sharedBy = entry.session?.sharedBy { parts.append("Shared by \(sharedBy)") }
        return parts.joined(separator: " · ")
    }

    /// The cover's own colors: what the cards are washed with and the pills are tinted
    /// by. Until the meeting has a cover, the gradient its sleeve wears.
    private func coverPalette(_ entry: YapMeetingLibraryEntry) -> YapVibesPalette {
        entry.cover.palette ?? YapCuratedCovers.triad(forID: entry.id, title: entry.title).palette
    }

    private func photos(of entry: YapMeetingLibraryEntry) -> [YapVisualMoment] {
        guard !isPrivacyLocked, !visual.isPrivacyLocked, let uuid = entry.uuid else { return [] }
        return visual.moments.filter { $0.meetingId == uuid }.sorted { $0.capturedAt < $1.capturedAt }
    }

    private func marks(of entry: YapMeetingLibraryEntry) -> [YapMomentBookmark] {
        model.bookmarks
            .filter { $0.sessionId != nil && $0.sessionId == entry.uuid }
            .sorted { $0.offsetSeconds < $1.offsetSeconds }
    }

    private func show(_ message: String) {
        toast = message
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            if toast == message { toast = nil }
        }
    }

    // MARK: - Tabs

    /// Brief, Transcript, Moments & Notes: the system's segmented control. Where it rests
    /// in the page it has nothing behind it; once it is held under the bar it gets the
    /// canvas, frosted, so what scrolls beneath it does not show through.
    private var tabBar: some View {
        Picker("Section", selection: $tab) {
            ForEach(Tab.allCases) { tab in
                Text(tab.rawValue).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .padding(.vertical, 8)
        .background {
            GeometryReader { proxy in
                let isHeld = proxy.frame(in: .named(Self.scrollSpace)).minY <= 1
                Rectangle()
                    .fill(.bar)
                    .opacity(isHeld ? 1 : 0)
                    .padding(.horizontal, -YapEditorialPalette.margin)
                    .overlay(alignment: .bottom) {
                        Divider()
                            .opacity(isHeld ? 1 : 0)
                            .padding(.horizontal, -YapEditorialPalette.margin)
                    }
            }
        }
        .padding(.vertical, -8)
        .accessibilityIdentifier("meeting_detail_tabs")
    }

    // MARK: - Hero

    /// The cover, as big as where it stands wants it. Tapped, it is shown whole.
    private func coverButton(_ entry: YapMeetingLibraryEntry, style: YapEditorialCoverSleeve.Style) -> some View {
        Button {
            isShowingCover = true
        } label: {
            YapEditorialCoverSleeve(meeting: entry, style: style, glyph: entry.isAmbient ? "waveform" : nil)
        }
        .buttonStyle(MeetingSleeveButtonStyle())
        .contextMenu { coverMenu(entry) }
        .accessibilityLabel("Cover")
        .accessibilityValue(coverDescription(entry))
        .accessibilityHint("Shows the whole cover")
        .accessibilityIdentifier("meeting_detail_cover")
    }

    /// The title, which is changed by typing over it.
    private var titleField: some View {
        TextField("Title", text: $titleDraft, axis: .vertical)
            .submitLabel(.done)
            .focused($titleFocused)
            .onChange(of: titleDraft) { before, text in
                let isTyped = text.trimmingCharacters(in: .whitespacesAndNewlines) != before.trimmingCharacters(in: .whitespacesAndNewlines)
                if titleFocused, isTyped { titleTyped = true }
                // Return on a title that can wrap is Done, not a new line.
                if text.contains("\n") {
                    titleSubmitted = true
                    titleDraft = text.replacingOccurrences(of: "\n", with: " ")
                    titleFocused = false
                }
            }
            .accessibilityLabel("Meeting title")
            .accessibilityHint("Double tap to rename")
            .accessibilityIdentifier("meeting_detail_title")
    }

    private func hero(_ entry: YapMeetingLibraryEntry, palette: YapVibesPalette) -> some View {
        VStack(spacing: 0) {
            coverButton(entry, style: .heroLarge)
            .padding(.top, 10)
            .padding(.bottom, 22)

            titleField
                .font(.title2.bold())
                .multilineTextAlignment(.center)
                .lineLimit(1...3)

            Text(meta(entry))
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
                .accessibilityIdentifier("meeting_detail_meta")

            facts(entry, on: scheme)
                .padding(.top, 6)

            actions(entry)
                .padding(.top, 18)
        }
        .frame(maxWidth: .infinity)
    }

    /// "Today, 2:15 PM · 24:10 · 3 speakers · 3,120 words". Under Privacy Lock, when and
    /// how long, and nothing about who.
    private func meta(_ entry: YapMeetingLibraryEntry) -> String {
        let day = YapMeetingLibrary.dayLabel(YapVibesDates.dayKey(for: entry.startedAt, calendar: .current))
        var parts = ["\(day), \(entry.startedAt.formatted(date: .omitted, time: .shortened))"]
        if entry.durationSeconds > 0 { parts.append(YapEditorialFormat.clock(entry.durationSeconds)) }
        if !isPrivacyLocked {
            if entry.speakerCount > 0 { parts.append(YapEditorialFormat.count(entry.speakerCount, "speaker")) }
            if entry.wordCount > 0 { parts.append(YapEditorialFormat.words(entry.wordCount)) }
        }
        return parts.joined(separator: " · ")
    }

    /// "Calm · 84 Chill": how it felt, as one quiet line under the title, the way an album's
    /// genre and year are set. One that came from a Mac says so; the rest are this iPhone's.
    private func facts(_ entry: YapMeetingLibraryEntry, on scheme: ColorScheme) -> some View {
        HStack(spacing: 6) {
            if let mood = entry.vibeMood {
                HStack(spacing: 5) {
                    // The same color the mood has on the ribbon under it.
                    Circle()
                        .fill(YapEditorialPalette.meetingMood(mood, scheme).opacity(mood == .neutral ? 0.3 : 1))
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text(mood.label)
                }
            }
            if let chill = entry.vibes?.chillScore {
                if entry.vibeMood != nil { Text("·").accessibilityHidden(true) }
                Text("\(chill) Chill")
                    .accessibilityLabel("Chill score \(chill)")
            }
            if let sharedBy = entry.session?.sharedBy, !isPrivacyLocked {
                Label("Shared by \(sharedBy)", systemImage: "person.crop.circle.badge.checkmark")
                    .labelStyle(.titleAndIcon)
                    .accessibilityIdentifier("meeting_detail_shared_by")
            }
            if entry.source == .mac {
                if entry.vibeMood != nil || entry.vibes?.chillScore != nil { Text("·").accessibilityHidden(true) }
                Label("From Mac", systemImage: "desktopcomputer")
                    .labelStyle(.titleAndIcon)
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("meeting_detail_facts")
    }

    /// Three things to do with a meeting, each one tap away: copy what came out of it,
    /// send it to somebody, and give it another cover. They are the system's own capsule
    /// buttons, glass where iOS has it. What quotes the meeting is not offered while
    /// Privacy Lock is on.
    private func actions(_ entry: YapMeetingLibraryEntry) -> some View {
        let shareable = shareText(entry)
        return HStack(spacing: 10) {
            if !isPrivacyLocked {
                Button {
                    if entry.brief.isEmpty {
                        model.copyToClipboard(entry.transcriptText)
                        show("Transcript Copied")
                    } else {
                        model.copyToClipboard(entry.shareableBrief)
                        show("Brief Copied")
                    }
                } label: {
                    MeetingActionLabel(
                        title: entry.brief.isEmpty && entry.hasTranscript ? "Copy Text" : "Copy Brief", systemImage: "doc.on.doc"
                    )
                }
                .disabled(shareable == nil)
                .accessibilityIdentifier("meeting_detail_copy")

                // The deck has a Share key of its own.
                if !showsDeck(entry) {
                    ShareLink(item: shareable ?? entry.title) {
                        MeetingActionLabel(title: "Share", systemImage: "square.and.arrow.up")
                    }
                    .disabled(shareable == nil)
                    .accessibilityIdentifier("meeting_detail_share")
                }
            } else {
                Button {
                    titleFocused = true
                } label: {
                    MeetingActionLabel(title: "Rename", systemImage: "pencil")
                }
                .accessibilityIdentifier("meeting_detail_rename")
            }

            if entry.canComposeCover {
                Button {
                    model.regenerateMeetingCover(id: entry.id)
                } label: {
                    MeetingActionLabel(title: "New Cover", systemImage: "sparkles")
                }
                .accessibilityHint("Composes another cover for this meeting")
                .accessibilityIdentifier("meeting_detail_new_cover")
            } else if !isPrivacyLocked {
                Button {
                    tab = .moments
                    notesFocused = true
                } label: {
                    MeetingActionLabel(title: "Notes", systemImage: "square.and.pencil")
                }
                .accessibilityIdentifier("meeting_detail_notes")
            }
        }
        .modifier(MeetingActionButtons())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meeting_detail_actions")
    }

    /// The brief and the transcript as one text, or whichever there is.
    private func shareText(_ entry: YapMeetingLibraryEntry) -> String? {
        guard entry.hasTranscript || !entry.brief.isEmpty else { return nil }
        return entry.hasTranscript ? entry.shareableBrief + "\n\n" + entry.transcriptText : entry.shareableBrief
    }

    private func coverDescription(_ entry: YapMeetingLibraryEntry) -> String {
        switch entry.cover.source {
        case .generated where YapMacStudio.isPainted(entry): return "Painted on your Mac"
        case .generated: return entry.cover.style.map { "\($0.displayName), composed on this iPhone" } ?? "Composed on this iPhone"
        case .mac: return "Painted on your Mac"
        case .photo: return "A photo from this meeting"
        case .pending: return "Not made yet"
        case .hidden: return "Hidden by Privacy Lock"
        }
    }

    private func commitTitle(_ entry: YapMeetingLibraryEntry) {
        let name = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only tapped and left, it stays Yap's to replace. Nor does it go back over a title Yap
        // found in the meantime, unless it was typed.
        let isTheirs = titleTyped || name != titleBeforeEditing || (titleSubmitted && entry.title == titleBeforeEditing)
        guard !name.isEmpty, isTheirs else {
            titleDraft = entry.title
            return
        }
        // The same title typed again is theirs now, and no longer Yap's to replace.
        if entry.takesTitle(name) {
            model.renameMeeting(id: entry.id, to: name)
        }
    }

    private func generateTitle(_ entry: YapMeetingLibraryEntry) {
        Task { @MainActor in
            if await !model.generateMeetingTitle(id: entry.id) {
                show("No Title Found")
            }
        }
    }

    // MARK: - Cover

    /// What can be done with the cover: on the sleeve's long press, and in the menu.
    @ViewBuilder
    private func coverMenu(_ entry: YapMeetingLibraryEntry) -> some View {
        if entry.cover.source != .hidden {
            Button {
                isShowingCover = true
            } label: {
                Label("View Full Cover", systemImage: "arrow.up.left.and.arrow.down.right")
            }
        }
        if entry.canComposeCover {
            Button {
                model.regenerateMeetingCover(id: entry.id)
            } label: {
                Label("Regenerate Cover Art", systemImage: "sparkles")
            }
            if let mac = YapMacStudio.mac(model) {
                Button {
                    show("Painting on \(mac.macName)…")
                    studio.paintCover(entry, model) { show($0) }
                } label: {
                    Label("Paint on \(mac.macName)", systemImage: "paintbrush")
                }
                .disabled(studio.working != nil)
                .accessibilityIdentifier("meeting_detail_paint_cover")
            }
        }
        let photos = photos(of: entry)
        if !photos.isEmpty {
            Menu {
                ForEach(photos) { photo in
                    Button {
                        model.useMeetingPhotoAsCover(id: entry.id, photoID: photo.id)
                    } label: {
                        Label(
                            "\(photo.kind.displayLabel), \(photo.capturedAt.formatted(date: .omitted, time: .shortened))",
                            systemImage: entry.cover.photoID == photo.id ? "checkmark" : photo.kind.symbolName
                        )
                    }
                }
            } label: {
                Label("Use Photo as Cover", systemImage: "photo")
            }
        }
        if entry.cover.isChosen {
            Button {
                model.resetMeetingCover(id: entry.id)
            } label: {
                Label(entry.vibes?.artwork != nil ? "Use the Mac's Cover" : "Reset Generated Cover", systemImage: "arrow.uturn.backward")
            }
        }
    }

    private func menu(_ entry: YapMeetingLibraryEntry) -> some View {
        Menu {
            if !isPrivacyLocked {
                if !entry.brief.isEmpty {
                    Button {
                        model.copyToClipboard(entry.shareableBrief)
                        show("Brief Copied")
                    } label: {
                        Label("Copy Brief", systemImage: "doc.on.doc")
                    }
                }
                if entry.hasTranscript, !entry.isRecording {
                    // The question is still to be written: this only says what it is about.
                    Button { model.askMakima(draft: "“\(entry.title)” ") } label: { Label("Ask Makima About This", systemImage: "bubble.left") }
                }
                if entry.hasTranscript {
                    Button {
                        model.copyToClipboard(entry.transcriptText)
                        show("Transcript Copied")
                    } label: {
                        Label("Copy Transcript", systemImage: "text.quote")
                    }
                }
                if let text = shareText(entry) {
                    ShareLink(item: text)
                }
                YapSendMeetingInChatButton(entry: entry)
            }
            Button {
                titleFocused = true
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            if !isPrivacyLocked, model.canNameMeeting(id: entry.id) {
                Button {
                    generateTitle(entry)
                } label: {
                    Label("Generate Title", systemImage: "text.badge.star")
                }
                .disabled(model.isNamingMeeting(id: entry.id))
                .accessibilityIdentifier("meeting_detail_generate_title")
            }
            if hasAudio, !entry.isRecording, let mac = YapMacStudio.mac(model) {
                Button {
                    show("Cleaning up on \(mac.macName)…")
                    studio.isolateVoice(entry, model) { show($0) }
                } label: {
                    Label("Clean Up Voices on \(mac.macName)", systemImage: "waveform.badge.mic")
                }
                .disabled(studio.working != nil)
                .accessibilityIdentifier("meeting_detail_clean_voice")
            }
            Section("Cover") {
                coverMenu(entry)
            }
            if entry.session != nil {
                Button(role: .destructive) {
                    isConfirmingDelete = true
                } label: {
                    Label("Delete Meeting", systemImage: "trash")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("More")
        .accessibilityIdentifier("meeting_detail_menu")
    }

    // MARK: - Speakers

    /// A name can be given to a speaker of a meeting whose transcript is here.
    private func canRenameSpeakers(_ entry: YapMeetingLibraryEntry) -> Bool {
        entry.hasTranscript && entry.uuid != nil && entry.turns.contains { $0.sessionId != nil }
    }

    private var isRenamingSpeaker: Binding<Bool> {
        Binding(
            get: { renamingSpeaker != nil },
            set: { if !$0 { renamingSpeaker = nil } }
        )
    }

    private func beginRenaming(_ speaker: String) {
        // A name Yap gave is replaced; a name somebody gave is corrected.
        speakerNameDraft = YapSpeakerLabel.isGenerated(speaker) ? "" : speaker
        renamingSpeaker = speaker
    }

    private func commitSpeakerName(_ entry: YapMeetingLibraryEntry) {
        defer {
            renamingSpeaker = nil
            speakerNameDraft = ""
        }
        guard let old = renamingSpeaker, let name = YapSpeakerLabel.cleaned(speakerNameDraft), name != old else { return }
        model.renameSpeaker(inMeetingID: entry.id, from: old, to: name)
        if speakerFilter == YapSpeakerPalette.normalized(old) {
            speakerFilter = YapSpeakerPalette.normalized(name)
        }
        show("Renamed to \(name)")
    }

    /// Shows one speaker's turns alone, or everybody's again.
    private func showOnly(_ speaker: String?) {
        let key = speaker.map(YapSpeakerPalette.normalized)
        YapHaptics.light()
        speakerFilter = speakerFilter == key ? nil : key
        if speakerFilter != nil {
            query = ""
            focusedTurn = nil
            tab = .transcript
        }
    }

    /// Who spoke, and how much of what was said was theirs: one bar cut in their colors,
    /// and a row each. A row's menu gives that speaker a name, or shows their turns alone.
    /// A meeting from the Mac has no transcript here, so it shows what the Mac counted:
    /// how long you spoke and how long you listened.
    @ViewBuilder
    private func speakersCard(
        _ entry: YapMeetingLibraryEntry, tints: [String: YapSpeakerTint], palette: YapVibesPalette, scroller: ScrollViewProxy
    ) -> some View {
        let shares = YapMeetingSpeakers.shares(turns: entry.turns)
        let speaking = entry.vibes?.speakingSeconds ?? 0
        let listening = entry.vibes?.listeningSeconds ?? 0
        let isIdentifying = entry.uuid != nil && model.identifyingSpeakersMeetingID == entry.uuid
        if !shares.isEmpty || speaking + listening > 0 || isIdentifying {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    MeetingSectionHeader(
                        title: shares.isEmpty ? "Talk Balance" : "Speakers",
                        count: shares.isEmpty ? (entry.speakerCount > 0 ? entry.speakerCount : nil) : shares.count
                    )
                    if isIdentifying {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Identifying speakers…")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("meeting_detail_identifying")
                    }
                }
                .padding(.bottom, 12)

                if !shares.isEmpty {
                    MeetingTalkShareBar(shares: shares, tints: tints, selected: speakerFilter)
                        .padding(.bottom, 6)
                    ForEach(Array(shares.enumerated()), id: \.element.id) { index, share in
                        if index > 0 {
                            Divider().padding(.leading, 22)
                        }
                        speakerRow(share, entry: entry, tints: tints)
                    }
                } else if speaking + listening > 0 {
                    MeetingTalkBalance(speakingSeconds: speaking, listeningSeconds: listening)
                }

                speakerEngineNote(entry)
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .meetingCard(wash: palette.dominant.color)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("meeting_detail_speakers")
        }
    }

    /// One speaker: their color, their name, their share. The whole row is a menu.
    private func speakerRow(
        _ share: YapSpeakerTalkShare, entry: YapMeetingLibraryEntry, tints: [String: YapSpeakerTint]
    ) -> some View {
        let tint = YapSpeakerPalette.tint(for: share.speaker, in: tints)
        let isSelected = speakerFilter == share.id
        let canRename = canRenameSpeakers(entry)
        // A name Yap gave is waiting for a real one, and says so.
        let wantsName = canRename && YapSpeakerLabel.isGenerated(share.speaker)
        return Menu {
            if canRename {
                Button {
                    beginRenaming(share.speaker)
                } label: {
                    Label("Rename Speaker…", systemImage: "pencil")
                }
            }
            Button {
                showOnly(share.speaker)
            } label: {
                Label(
                    isSelected ? "Show All Speakers" : "Show Only Their Turns",
                    systemImage: isSelected ? "person.2" : "line.3.horizontal.decrease.circle"
                )
            }
        } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(tint.fillColor)
                    .frame(width: 12, height: 12)
                Text(share.speaker)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if wantsName {
                    Label("Name", systemImage: "pencil")
                        .labelStyle(.titleAndIcon)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if isSelected {
                    Image(systemName: "line.3.horizontal.decrease.circle.fill")
                        .foregroundStyle(tint.fillColor)
                }
                Text(share.percentLabel)
                    .font(.body)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            // A full row of iOS: forty-four points to hit.
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            // One thing to VoiceOver, not a dot, a name, a number and an arrow.
            .accessibilityElement(children: .ignore)
        }
        .accessibilityLabel("\(share.speaker), \(share.percentLabel) of the talking")
        .accessibilityHint(canRename ? "Renames this speaker, or shows only their turns" : "Shows only their turns")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("meeting_detail_speaker_row")
    }

    /// How the speakers were told apart, said once and quietly under the list. A meeting
    /// recorded without the speaker model was told apart by pitch and timbre alone, which
    /// takes two voices that sound alike for one: the line says so and leads to Model
    /// Storage.
    @ViewBuilder
    private func speakerEngineNote(_ entry: YapMeetingLibraryEntry) -> some View {
        switch entry.speakerEngine {
        case .acoustic?:
            Divider()
            if hasSpeakerModel {
                Label("The speaker model is installed, for the next meeting on.", systemImage: "waveform")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .accessibilityIdentifier("meeting_detail_speaker_engine")
            } else {
                Button {
                    model.openSettings(.models)
                } label: {
                    HStack(spacing: 8) {
                        Label("Improve speaker separation", systemImage: "waveform")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens Model Storage")
                .accessibilityIdentifier("meeting_detail_install_speaker_model")
            }
        case .neural?:
            Divider()
            Label("Speaker AI · Told apart on this iPhone", systemImage: "person.wave.2")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .accessibilityIdentifier("meeting_detail_speaker_engine")
        case nil:
            EmptyView()
        }
    }

    // MARK: - Mood & Soundscape Deck

    private func bands(_ entry: YapMeetingLibraryEntry) -> [YapMoodBand] {
        if let vibes = entry.vibes {
            let timed = YapMoodRibbon.bands(samples: vibes.moodTimeline, duration: entry.durationSeconds)
            return timed.isEmpty ? YapMoodRibbon.bands(shares: vibes.moods) : timed
        }
        guard let first = entry.turns.first?.timestamp else { return [] }
        return YapMoodRibbon.bands(
            turns: entry.turns, start: first, end: first.addingTimeInterval(entry.durationSeconds)
        )
    }

    @ViewBuilder
    private func deck(_ entry: YapMeetingLibraryEntry, palette: YapVibesPalette) -> some View {
        let bands = bands(entry)
        let sounds = entry.vibes?.sounds ?? []
        if !bands.isEmpty || !sounds.isEmpty {
            // A cover the Mac painted lends its colors to the ribbon; otherwise the moods
            // keep their own, and are named under it.
            let tint: YapEditorialMoodRibbon.Tint = entry.cover.source == .mac ? .cover(palette) : .meeting
            VStack(alignment: .leading, spacing: 12) {
                MeetingSectionHeader(title: "Mood", trailing: entry.vibes?.chillScore.map { "\($0) Chill" })
                if !bands.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        YapEditorialMoodRibbon(bands: bands, height: 10, tint: tint)
                        HStack {
                            Text(YapEditorialFormat.clock(0))
                            Spacer()
                            Text(YapEditorialFormat.clock(entry.durationSeconds))
                        }
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                        if tint == .meeting {
                            YapMoodLegend(moods: bands.compactMap(\.mood), tint: .meeting)
                        } else if let shares = entry.vibes?.moods, !shares.isEmpty {
                            // The cover's colors say when, not which: the moods are named in words.
                            Text(shares.prefix(3).map { "\($0.label) \($0.fraction.formatted(.percent.precision(.fractionLength(0))))" }.joined(separator: " · "))
                                .font(.footnote)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Mood over the meeting")
                }

                if !sounds.isEmpty {
                    VibeFlowLayout(spacing: 6, lineSpacing: 6) {
                        ForEach(sounds) { sound in
                            Label(
                                sound.count > 1 ? "\(sound.label) \(sound.count)" : sound.label,
                                systemImage: VibeFormat.symbol(for: sound)
                            )
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                            .accessibilityLabel(sound.count > 1 ? "\(sound.label), heard \(sound.count) times" : sound.label)
                        }
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .meetingCard(wash: palette.dominant.color)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("meeting_detail_deck")
        }
    }

    // MARK: - Transcript

    /// The turns on screen: everybody's, or one speaker's.
    private func shownTurns(_ entry: YapMeetingLibraryEntry) -> [YapTranscriptTurn] {
        guard let speakerFilter else { return entry.turns }
        return entry.turns.filter { YapSpeakerPalette.normalized($0.speaker) == speakerFilter }
    }

    private func matches(_ turns: [YapTranscriptTurn]) -> [UUID] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        return turns.filter {
            $0.text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                || $0.speaker.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }.map(\.id)
    }

    @ViewBuilder
    private func transcript(
        _ entry: YapMeetingLibraryEntry, tints: [String: YapSpeakerTint], scroller: ScrollViewProxy
    ) -> some View {
        if entry.hasTranscript {
            let turns = shownTurns(entry)
            let found = matches(turns)
            let marked = Set(model.bookmarks
                .filter { $0.sessionId != nil && $0.sessionId == entry.uuid }
                .compactMap { YapMeetingLibrary.turn(for: $0, in: entry.turns)?.id })
            let start = entry.clockStart
            let canRename = canRenameSpeakers(entry)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    searchField
                    if YapAppleOfflineTranslator.isSupported {
                        YapSubtitleToggle()
                    }
                    speakerMenu(entry)
                }
                if let speakerFilter, let name = entry.speakers.first(where: { YapSpeakerPalette.normalized($0) == speakerFilter }) {
                    // As Mail says which filter is on: in words, with the way out beside it.
                    HStack(spacing: 4) {
                        Text("Filtered by: \(name) · \(YapEditorialFormat.count(turns.count, "turn"))")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Button("Show All") {
                            showOnly(nil)
                        }
                        .accessibilityIdentifier("meeting_transcript_show_all")
                    }
                    .font(.footnote)
                    .frame(minHeight: 30)
                }
                if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                    HStack(spacing: 0) {
                        Text(found.isEmpty ? "No matches" : "\(min(matchIndex, found.count - 1) + 1) of \(found.count)")
                            .font(.footnote)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            step(-1, in: found, scroller: scroller)
                        } label: {
                            Image(systemName: "chevron.up").frame(width: 44, height: 36)
                        }
                        .accessibilityLabel("Previous Match")
                        Button {
                            step(1, in: found, scroller: scroller)
                        } label: {
                            Image(systemName: "chevron.down").frame(width: 44, height: 36)
                        }
                        .accessibilityLabel("Next Match")
                    }
                    .disabled(found.isEmpty)
                }
            }
            .onChange(of: query) { _, _ in
                matchIndex = 0
                focusedTurn = nil
            }

            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(turns) { turn in
                    MeetingTurnRow(
                        turn: turn,
                        tint: YapSpeakerPalette.tint(for: turn.speaker, in: tints),
                        stamp: YapEditorialFormat.clock(turn.timestamp.timeIntervalSince(start)),
                        rail: rail(turn.id, found: found),
                        isMarked: marked.contains(turn.id),
                        onCopy: {
                            model.copyToClipboard(turn.text)
                            show("Copied")
                        },
                        onRenameSpeaker: canRename ? { beginRenaming(turn.speaker) } : nil,
                        onSeek: showsDeck(entry) ? {
                            YapHaptics.light()
                            playback.seek(to: turn.timestamp.timeIntervalSince(start))
                            focusedTurn = turn.id
                        } : nil,
                        onPlay: playback.hasAudio ? {
                            playback.pause()
                            playback.seek(to: turn.timestamp.timeIntervalSince(start))
                            playback.play()
                        } : nil,
                        inChat: { await $0.draft(meeting: entry, from: turn.id, to: turn.id) }
                    )
                    .id(turn.id)
                    .onAppear { onScreen.ids.insert(turn.id) }
                    .onDisappear { onScreen.ids.remove(turn.id) }
                }
            }
            // While the transcript is read along, it goes on with the voice. Not under the deck, which
            // would be pushed away, and not for somebody who has scrolled somewhere else.
            .onChange(of: focusedTurn) { before, turn in
                guard isDeckAway, playback.isPlaying, let before, let turn, onScreen.ids.contains(before) else { return }
                withAnimation(.easeInOut(duration: 0.3)) { scroller.scrollTo(turn, anchor: .center) }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("meeting_transcript")
        } else {
            VStack(alignment: .leading, spacing: 12) {
                Label {
                    Text(macPage.hasSound(of: entry)
                        ? "This recording has no transcript."
                        : entry.source == .mac
                        ? "Full transcript lives on your Mac — showing synced summary, highlights & mood timeline."
                        : "This meeting's transcript is no longer on this iPhone. Its summary and moods are kept.")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: entry.source == .mac ? "desktopcomputer" : "clock.arrow.circlepath")
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("meeting_transcript_on_mac_note")

                let highlights = entry.vibes?.highlights ?? []
                if !highlights.isEmpty {
                    Divider()
                    MeetingSectionHeader(title: "Highlights", count: highlights.count)
                    ForEach(Array(highlights.enumerated()), id: \.offset) { _, highlight in
                        Label {
                            Text(highlight)
                                .font(.body)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "circle.fill")
                                .font(.system(size: 5))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .meetingCard()
        }
    }

    /// The system's search field, in the page: a magnifying glass, the words, and a
    /// button that clears them.
    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Search Transcript", text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searchFocused)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear Search")
            }
        }
        .font(.body)
        .padding(.horizontal, 8)
        .frame(minHeight: 36)
        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityIdentifier("meeting_transcript_search")
    }

    /// Whose turns are shown: "All Speakers", or one of them. A menu, with a tick on the
    /// one that is chosen.
    private func speakerMenu(_ entry: YapMeetingLibraryEntry) -> some View {
        Menu {
            Picker("Speaker", selection: Binding(
                get: { speakerFilter },
                set: { key in
                    speakerFilter = key
                    focusedTurn = nil
                }
            )) {
                Label("All Speakers", systemImage: "person.2").tag(String?.none)
                ForEach(entry.speakers, id: \.self) { speaker in
                    Text(speaker).tag(String?.some(YapSpeakerPalette.normalized(speaker)))
                }
            }
        } label: {
            Image(systemName: speakerFilter == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                .font(.title3)
                .frame(width: 44, height: 36)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Filter by Speaker")
        .accessibilityValue(entry.speakers.first { YapSpeakerPalette.normalized($0) == speakerFilter } ?? "All Speakers")
        .accessibilityIdentifier("meeting_transcript_filter")
    }

    private func rail(_ id: UUID, found: [UUID]) -> MeetingTurnRow.Rail? {
        if focusedTurn == id { return .focused }
        return found.contains(id) ? .match : nil
    }

    private func step(_ by: Int, in found: [UUID], scroller: ScrollViewProxy) {
        guard !found.isEmpty else { return }
        matchIndex = (min(matchIndex, found.count - 1) + by + found.count) % found.count
        focusedTurn = found[matchIndex]
        withAnimation(.snappy(duration: 0.25)) {
            scroller.scrollTo(found[matchIndex], anchor: .center)
        }
    }

    /// A card of Makima's led here: the playhead goes to its turn, and plays from its
    /// first word when the meeting's audio is on this iPhone.
    private func play(from citation: YapMakimaSource?, of entry: YapMeetingLibraryEntry, scroller: ScrollViewProxy) {
        model.tapeDestination = nil
        tapeJump?.cancel()
        // Asked again after each wait, of the saved settings too: they may have been locked elsewhere.
        func mayPlay() -> Bool {
            !Task.isCancelled && !isPrivacyLocked && model.store.isPrivacyLockConfirmedOff() && library.entry(entry.id)?.isLocked == false
        }
        guard mayPlay(), let citation, let id = UUID(uuidString: citation.item),
              let turn = entry.turns.first(where: { $0.id == id }) else { return }
        speakerFilter = nil
        query = ""
        tab = .transcript
        focusedTurn = id
        tapeJump = Task { @MainActor in
            // The transcript has to be laid out before it can be scrolled.
            try? await Task.sleep(for: .milliseconds(120))
            guard mayPlay() else { return }
            withAnimation(.snappy(duration: 0.3)) { scroller.scrollTo(id, anchor: .center) }
            // The deck gets the audio ready as it appears.
            try? await Task.sleep(for: .milliseconds(230))
            guard mayPlay() else { return }
            let start = entry.clockStart
            playback.pause()
            playback.seek(to: turn.timestamp.timeIntervalSince(start))
            // Without audio the playhead is on the line all the same, and stands there.
            if playback.hasAudio { playback.play() }
        }
    }

    /// Opens the page at the line that was searched for.
    private func showFocusTurn(of entry: YapMeetingLibraryEntry, scroller: ScrollViewProxy) async {
        guard let turn = focusTurn, !hasShownFocusTurn, !isPrivacyLocked, entry.turns.contains(where: { $0.id == turn }) else { return }
        hasShownFocusTurn = true
        tab = .transcript
        // The deck picks the line under its playhead as it comes up, and the page slides in.
        try? await Task.sleep(for: .milliseconds(450))
        guard !Task.isCancelled, !isPrivacyLocked else { return }
        focusedTurn = turn
        scroller.scrollTo(turn, anchor: .center)
        // Rows further up are measured on the way there. Once more, from close by.
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled, !isPrivacyLocked else { return }
        withAnimation(.snappy(duration: 0.25)) { scroller.scrollTo(turn, anchor: .center) }
    }

    /// Opens the transcript on one turn: from a mark, or from a line of the brief.
    private func jump(to turn: UUID, scroller: ScrollViewProxy) {
        YapHaptics.light()
        query = ""
        // The turn may be somebody's who is not the one being shown alone.
        speakerFilter = nil
        tab = .transcript
        focusedTurn = turn
        Task { @MainActor in
            // The transcript has to be laid out before it can be scrolled.
            try? await Task.sleep(for: .milliseconds(120))
            withAnimation(.snappy(duration: 0.3)) {
                scroller.scrollTo(turn, anchor: .center)
            }
        }
    }

    // MARK: - Moments & Notes

    @ViewBuilder
    private func momentsAndNotes(_ entry: YapMeetingLibraryEntry, scroller: ScrollViewProxy) -> some View {
        let marks = marks(of: entry)
        let photos = photos(of: entry)

        // An Ambient moment's marks are on the Ambient timeline, on the moment itself.
        if !entry.isAmbient {
            VStack(alignment: .leading, spacing: 10) {
                MeetingSectionHeader(title: "Bookmarks", count: marks.isEmpty ? nil : marks.count)
                if marks.isEmpty {
                    Text(entry.source == .mac
                        ? "Moments marked on your Mac stay with the recording there."
                        : "Tap Bookmark while a meeting is recording to mark a moment worth coming back to.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    VibeFlowLayout(spacing: 8, lineSpacing: 8) {
                        ForEach(marks) { mark in
                            let turn = YapMeetingLibrary.turn(for: mark, in: entry.turns)
                            Button {
                                if let turn { jump(to: turn.id, scroller: scroller) }
                            } label: {
                                Label {
                                    Text(mark.offsetLabel).monospacedDigit()
                                } icon: {
                                    Image(systemName: "bookmark.fill")
                                        .foregroundStyle(YapEditorialPalette.ochre)
                                }
                            }
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                            .tint(.secondary)
                            .foregroundStyle(.primary)
                            .disabled(turn == nil)
                            .accessibilityLabel("Bookmark at \(mark.offsetLabel)")
                            .accessibilityHint(turn == nil ? "" : "Shows this moment in the transcript")
                            .contextMenu {
                                Button(role: .destructive) {
                                    model.deleteBookmark(mark)
                                } label: {
                                    Label("Remove Bookmark", systemImage: "bookmark.slash")
                                }
                            }
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("meeting_bookmarks")
                }
            }
        }

        if !photos.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                MeetingSectionHeader(title: "Whiteboards & Slides", count: photos.count)
                ForEach(photos) { photo in
                    MeetingVisualCard(moment: photo) { viewing = photo }
                        .contextMenu {
                            Button {
                                model.useMeetingPhotoAsCover(id: entry.id, photoID: photo.id)
                                show("Cover Changed")
                            } label: {
                                Label("Use as Cover", systemImage: "photo")
                            }
                        }
                }
            }
        }

        VStack(alignment: .leading, spacing: 8) {
            MeetingSectionHeader(title: "Notes")
            ZStack(alignment: .topLeading) {
                if notesDraft.isEmpty {
                    Text("Write anything worth keeping. It is saved as you type.")
                        .font(.body)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 17)
                        .padding(.vertical, 18)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $notesDraft)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .focused($notesFocused)
                    .frame(minHeight: 200)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .accessibilityLabel("Meeting notes")
                    .accessibilityIdentifier("meeting_notes_editor")
            }
            .meetingCard()
            .onChange(of: notesDraft) { _, _ in
                guard notesLoaded else { return }
                saveNotesTask?.cancel()
                let id = entry.id
                saveNotesTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(600))
                    guard !Task.isCancelled else { return }
                    saveNotes(id)
                }
            }
            if entry.source == .mac {
                Text("Kept on this iPhone. Notes written here are not sent to your Mac.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
        }
    }

    private func loadNotes(_ entry: YapMeetingLibraryEntry) {
        // Under the lock the entry has no notes in it; an empty editor saved over them
        // would erase what was written.
        guard !isPrivacyLocked else { return }
        notesDraft = entry.notes
        notesLoaded = true
    }

    private func saveNotes(_ id: String) {
        guard notesLoaded, !isPrivacyLocked else { return }
        model.setMeetingNotes(id: id, notesDraft)
    }
}

// MARK: - Deck Bars

/// The navigation bar of a page that opens on a deck is the top of the deck's housing.
/// A page with no deck keeps the bar it has.
private struct MeetingDeckBars: ViewModifier {
    let deck: YapDeck?

    func body(content: Content) -> some View {
        if let deck {
            content.yapDeckBars(deck).yapDeckTabBar(deck)
        } else {
            content
        }
    }
}

// MARK: - Native Surfaces

/// A card of this page: the system's grouped surface with a continuous corner, as a row
/// group in Settings or a card in Health has. Where a cover lends it color, a little of
/// it is laid over.
private struct MeetingCard: ViewModifier {
    /// The cover's main color, for the two cards that carry a drawing of the meeting.
    var wash: Color?

    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        content
            .background {
                shape.fill(Color(.secondarySystemGroupedBackground))
                if let wash {
                    shape.fill(wash.opacity(scheme == .dark ? 0.16 : 0.07))
                }
            }
            .clipShape(shape)
    }
}

extension View {
    func meetingCard(wash: Color? = nil) -> some View {
        modifier(MeetingCard(wash: wash))
    }
}

/// A heading on the page, as a grouped list's is on iOS 26: semibold, in the label
/// color, with a quiet count beside it and something small at the far end.
struct MeetingSectionHeader: View {
    let title: String
    var count: Int? = nil
    var trailing: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title)
                .font(.headline)
            if let count {
                Text("\(count)")
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing)
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Hero Parts

/// The sleeve sinks a little under the finger.
private struct MeetingSleeveButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.975 : 1)
            .animation(.snappy(duration: 0.18), value: configuration.isPressed)
    }
}

/// The three actions under a meeting's title are the system's capsule buttons: Liquid
/// Glass on iOS 26, bordered before it.
struct MeetingActionButtons: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
                .tint(.primary)
        } else {
            content
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .tint(.primary)
        }
    }
}

/// What one of them says: an icon and a word on one line, as wide as its share of the
/// row and tall enough to be hit with a thumb.
struct MeetingActionLabel: View {
    let title: String
    let systemImage: String

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .imageScale(.small)
            Text(title)
                .lineLimit(1)
        }
        .font(.subheadline.weight(.semibold))
        // Three share a row on a narrow iPhone: a word shrinks a little before it is cut.
        .minimumScaleFactor(0.85)
        .frame(maxWidth: .infinity, minHeight: 30)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Talk Share

/// How the talking was shared out: one rounded bar, a stretch for each speaker in their
/// color, as wide as their share of the words. With one speaker's turns shown alone, the
/// others' stretches fade.
struct MeetingTalkShareBar: View {
    let shares: [YapSpeakerTalkShare]
    let tints: [String: YapSpeakerTint]
    /// The speaker being shown alone, as `YapSpeakerPalette.normalized`.
    var selected: String? = nil
    var height: CGFloat = 12

    var body: some View {
        GeometryReader { proxy in
            let gap: CGFloat = 2
            let room = max(0, proxy.size.width - gap * CGFloat(max(0, shares.count - 1)))
            // Nobody who spoke is too thin to see, and the widths still add up.
            let floor = min(8, room / CGFloat(max(1, shares.count)))
            let spare = max(0, room - floor * CGFloat(shares.count))
            HStack(spacing: gap) {
                ForEach(shares) { share in
                    let tint = YapSpeakerPalette.tint(for: share.speaker, in: tints)
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(tint.fillColor)
                        .opacity(selected == nil || selected == share.id ? 1 : 0.22)
                        .frame(width: floor + spare * CGFloat(share.fraction))
                }
            }
        }
        .frame(height: height)
        .clipShape(Capsule())
        .animation(.snappy(duration: 0.24), value: selected)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Talk share: " + shares.map { "\($0.speaker) \($0.percentLabel)" }.joined(separator: ", "))
        .accessibilityIdentifier("meeting_detail_talk_share")
    }
}

// MARK: - The Whole Cover

/// The cover by itself, in a sheet: as large as the sheet lets it be, with what it is and
/// what can be done with it. Half the screen to begin with, the whole of it when pulled up.
struct MeetingCoverSheet: View {
    let meetingID: String

    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var library: YapEditorialLibraryModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let entry = library.entry(meetingID), entry.cover.source != .hidden {
                    content(entry)
                } else {
                    ContentUnavailableView("No Cover", systemImage: "square.dashed")
                }
            }
            .navigationTitle("Cover")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("meeting_cover_done")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .accessibilityIdentifier("meeting_cover_sheet")
    }

    private func content(_ entry: YapMeetingLibraryEntry) -> some View {
        let cover = entry.cover
        let palette = cover.palette ?? YapCuratedCovers.triad(forID: entry.id, title: entry.title).palette
        return GeometryReader { proxy in
            // The cover takes what the caption and the buttons leave it.
            let side = max(120, min(proxy.size.width - 40, proxy.size.height - 150))
            let shape = RoundedRectangle(cornerRadius: side > 260 ? 22 : 16, style: .continuous)
            VStack(spacing: 14) {
                ZStack {
                    VibePaletteGradient(palette: palette)
                    YapCoverPicture(
                        reference: cover.reference,
                        palette: palette,
                        localCoverFilename: cover.photoFilename,
                        generated: cover.generatedCover,
                        pixels: YapMeetingCoverArt.pixels
                    )
                }
                .frame(width: side, height: side)
                .clipShape(shape)
                .shadow(color: palette.dominant.color.opacity(0.35), radius: 24, y: 12)
                .accessibilityHidden(true)

                VStack(spacing: 2) {
                    Text(title(cover))
                        .font(.headline)
                    Text(subtitle(cover))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                }
                .padding(.horizontal, 24)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("meeting_cover_caption")

                HStack(spacing: 10) {
                    if entry.canComposeCover {
                        Button {
                            model.regenerateMeetingCover(id: entry.id)
                        } label: {
                            MeetingActionLabel(title: "New Cover", systemImage: "sparkles")
                        }
                        .accessibilityIdentifier("meeting_cover_new")
                    }
                    if let generated = cover.generatedCover {
                        ShareLink(item: generated.url) {
                            MeetingActionLabel(title: "Share", systemImage: "square.and.arrow.up")
                        }
                    }
                    if cover.isChosen {
                        Button {
                            model.resetMeetingCover(id: entry.id)
                        } label: {
                            MeetingActionLabel(title: "Reset", systemImage: "arrow.uturn.backward")
                        }
                        .accessibilityIdentifier("meeting_cover_reset")
                    }
                }
                .modifier(MeetingActionButtons())
                .padding(.horizontal, 20)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.vertical, 8)
    }

    private func title(_ cover: YapMeetingCover) -> String {
        switch cover.source {
        case .generated: return cover.style?.displayName ?? "Cover"
        case .mac: return "Painted on Your Mac"
        case .photo: return "Photo From This Meeting"
        case .pending, .hidden: return "No Cover Yet"
        }
    }

    private func subtitle(_ cover: YapMeetingCover) -> String {
        switch cover.source {
        case .generated:
            return cover.localCoverURL == nil
                ? "Being composed on this iPhone…"
                : "Composed on this iPhone from how the meeting went: its moods, its speakers, its length and the hour."
        case .mac: return "Your Mac painted this cover and sent it with the meeting."
        case .photo: return "Chosen from the photos taken while it was recorded."
        case .pending, .hidden: return "A cover is composed once the meeting is over."
        }
    }
}

// MARK: - Talk Balance

/// How the time split between you and everyone else: one bar, both ends named. Your share
/// is the caret orange.
struct MeetingTalkBalance: View {
    let speakingSeconds: Double
    let listeningSeconds: Double

    var body: some View {
        let total = speakingSeconds + listeningSeconds
        VStack(spacing: 8) {
            GeometryReader { proxy in
                let share = total > 0 ? CGFloat(speakingSeconds / total) : 0.5
                let width = max(0, proxy.size.width - 2)
                HStack(spacing: 2) {
                    Capsule()
                        .fill(YapEditorialPalette.accent)
                        .frame(width: max(speakingSeconds > 0 ? 6 : 0, width * share))
                    Capsule()
                        .fill(Color(.tertiarySystemFill))
                }
            }
            .frame(height: 12)
            HStack {
                LabeledContent("Speaking", value: VibeFormat.duration(speakingSeconds))
                    .fixedSize()
                Spacer(minLength: 12)
                LabeledContent("Listening", value: VibeFormat.duration(listeningSeconds))
                    .fixedSize()
            }
            .font(.subheadline)
            .monospacedDigit()
        }
        .padding(.bottom, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Talk balance: speaking \(VibeFormat.duration(speakingSeconds)), listening \(VibeFormat.duration(listeningSeconds))")
    }
}

// MARK: - Brief

/// The summary, what was decided, what there is to do, what is still open, and the photos
/// taken while it was being said. Each is a grouped card, its rows parted by dividers.
private struct MeetingBriefSection: View {
    let entry: YapMeetingLibraryEntry
    let photos: [YapVisualMoment]
    @Binding var viewing: YapVisualMoment?
    /// Shows a line's turn in the transcript.
    let onOpenTurn: (UUID) -> Void

    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        let brief = entry.brief
        if brief.isEmpty, photos.isEmpty {
            ContentUnavailableView {
                Label("Nothing to Brief Yet", systemImage: "text.badge.checkmark")
            } description: {
                Text(entry.hasTranscript
                    ? "No decision, action item or open question was heard in this meeting. The transcript has everything that was said."
                    : "This meeting has no summary yet. It appears here once your Mac has written one and synced.")
            }
            .frame(maxWidth: .infinity)
            .meetingCard()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("meeting_brief_empty")
        } else {
            VStack(alignment: .leading, spacing: 24) {
                if let summary = brief.summary {
                    VStack(alignment: .leading, spacing: 8) {
                        MeetingSectionHeader(title: "Summary")
                        Text(summary)
                            .font(.body)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .meetingCard()
                            .accessibilityIdentifier("meeting_brief_summary")
                    }
                }

                if !brief.decisions.isEmpty {
                    section("Decisions", count: brief.decisions.count) {
                        rows(brief.decisions) { item in
                            line(item, systemImage: "checkmark.seal.fill", tint: .secondary)
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("meeting_brief_decisions")
                }

                if !brief.actions.isEmpty {
                    let done = brief.actions.filter { model.isActionCompleted($0.id) }.count
                    section("Action Items", count: brief.actions.count, trailing: "\(done) of \(brief.actions.count) done") {
                        // How far through them: the system's progress bar.
                        ProgressView(value: Double(done), total: Double(max(1, brief.actions.count)))
                            .tint(YapTheme.success)
                            .padding(.horizontal, 16)
                            .padding(.top, 14)
                            .padding(.bottom, 4)
                            .animation(.snappy(duration: 0.24), value: done)
                            .accessibilityHidden(true)
                        rows(brief.actions) { item in
                            MeetingActionRow(item: item, onOpenTurn: onOpenTurn)
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("meeting_brief_actions")
                }

                if !brief.questions.isEmpty {
                    section("Open Questions", count: brief.questions.count) {
                        rows(brief.questions) { item in
                            line(item, systemImage: "questionmark.circle", tint: YapEditorialPalette.ochre)
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("meeting_brief_questions")
                }

                if !brief.keyPoints.isEmpty {
                    section("Key Points", count: brief.keyPoints.count) {
                        ForEach(Array(brief.keyPoints.enumerated()), id: \.offset) { index, point in
                            if index > 0 {
                                Divider().padding(.leading, 48)
                            }
                            Label {
                                Text(point)
                                    .font(.body)
                                    .fixedSize(horizontal: false, vertical: true)
                            } icon: {
                                Image(systemName: "circle.fill")
                                    .font(.system(size: 6))
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                    }
                }

                if !photos.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        MeetingSectionHeader(title: "Whiteboards & Slides", count: photos.count)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 12) {
                                ForEach(photos) { photo in
                                    Button {
                                        viewing = photo
                                    } label: {
                                        VStack(alignment: .leading, spacing: 6) {
                                            YapVisualThumbnail(moment: photo, side: 120, cornerRadius: 12)
                                                .yapMediaZoomSource(photo.id, group: "meeting", cornerRadius: 12)
                                            Text(photo.kind.displayLabel)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("\(photo.kind.displayLabel), \(photo.capturedAt.formatted(date: .omitted, time: .shortened))")
                                    .accessibilityHint("Shows the photo")
                                }
                            }
                        }
                        .scrollClipDisabled()
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("meeting_brief_visuals")
                }
            }
        }
    }

    private func section<Rows: View>(
        _ title: String, count: Int, trailing: String? = nil, @ViewBuilder rows: () -> Rows
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            MeetingSectionHeader(title: title, count: count, trailing: trailing)
            VStack(alignment: .leading, spacing: 0) {
                rows()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .meetingCard()
        }
    }

    /// The lines of one card, a divider between each two, inset past the icon as a
    /// grouped list's are.
    private func rows<Row: View>(_ items: [YapBriefItem], @ViewBuilder row: @escaping (YapBriefItem) -> Row) -> some View {
        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
            if index > 0 {
                Divider().padding(.leading, 48)
            }
            row(item)
        }
    }

    /// A decision or a question: its mark, the words, and who said them. With the
    /// transcript here, a tap shows the turn it was read off.
    @ViewBuilder
    private func line(_ item: YapBriefItem, systemImage: String, tint: Color) -> some View {
        let row = Label {
            MeetingBriefText(item: item, isDone: false)
        } icon: {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
        if let turn = item.turnID {
            Button {
                onOpenTurn(turn)
            } label: {
                row
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows it in the transcript")
        } else {
            row.accessibilityElement(children: .combine)
        }
    }
}

/// The words of a brief line, and who said them when that is known.
private struct MeetingBriefText: View {
    let item: YapBriefItem
    let isDone: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(item.text)
                .font(.body)
                .strikethrough(isDone, color: .secondary)
                .foregroundStyle(isDone ? .secondary : .primary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            if let speaker = item.speaker, !YapEditorialFormat.isGenericSpeaker(speaker) {
                Text(speaker)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One thing to do, with a circle to tick, as Reminders has. Ticked, it stays where it is
/// and is struck through.
private struct MeetingActionRow: View {
    let item: YapBriefItem
    let onOpenTurn: (UUID) -> Void

    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        let done = model.isActionCompleted(item.id)
        HStack(alignment: .top, spacing: 4) {
            Button {
                model.toggleActionCompleted(item.id)
            } label: {
                Image(systemName: done ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .foregroundStyle(done ? YapTheme.success : Color.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(done ? "Done" : "Not done")
            .accessibilityHint("Double tap to change")
            .accessibilityIdentifier("meeting_action_checkbox")

            Group {
                if let turn = item.turnID {
                    Button {
                        onOpenTurn(turn)
                    } label: {
                        MeetingBriefText(item: item, isDone: done)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Shows it in the transcript")
                } else {
                    MeetingBriefText(item: item, isDone: done)
                }
            }
            .padding(.vertical, 11)
        }
        .padding(.leading, 4)
        .padding(.trailing, 16)
        .frame(minHeight: 44)
        .animation(.snappy(duration: 0.18), value: done)
    }
}

// MARK: - Transcript Turn

/// One turn of a transcript: the speaker's dot and name in their color, when it was said,
/// and the words. Down its side runs a 2 pt rail in the speaker's color, so a change of
/// voice can be seen along the page's edge; a turn a search or a mark points at carries
/// the rail in ink or in ochre.
struct MeetingTurnRow: View {
    enum Rail {
        /// The search found it.
        case match
        /// The one a mark, a brief line or the search's arrows landed on.
        case focused
    }

    let turn: YapTranscriptTurn
    let tint: YapSpeakerTint
    /// "14:22", from the start of the meeting.
    let stamp: String
    var rail: Rail? = nil
    var isMarked = false
    var onCopy: (() -> Void)? = nil
    /// Gives the speaker of this turn a name: a tap on the name, where that can be done.
    var onRenameSpeaker: (() -> Void)? = nil
    /// Moves the playhead to this turn: a tap on it.
    var onSeek: (() -> Void)? = nil
    /// The same, and plays from there.
    var onPlay: (() -> Void)? = nil
    /// Makes this line ready for a chat.
    var inChat: ((YapChatMediaService) async -> YapChatDraft?)? = nil

    @Environment(\.colorScheme) private var scheme
    @ObservedObject private var translation = YapOfflineTranslationService.shared

    /// The row is read as one, by its own label, so the subtitle has to be in it.
    private var spokenSubtitle: String {
        guard case .subtitle(let subtitle)? = translation.line(for: turn) else { return "" }
        return ". Translation: \(subtitle.translatedText)"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            RoundedRectangle(cornerRadius: 1, style: .continuous)
                .fill(railColor)
                .frame(width: 2)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let onRenameSpeaker {
                        Button(action: onRenameSpeaker) {
                            speakerName
                                // Taller than the word, so it can be hit with a thumb.
                                .padding(.vertical, 8)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.vertical, -8)
                    } else {
                        speakerName
                    }
                    Text(stamp)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    if isMarked {
                        Image(systemName: "bookmark.fill")
                            .font(.caption2)
                            .foregroundStyle(YapEditorialPalette.ochre)
                            .accessibilityLabel("Bookmarked")
                    }
                    Spacer(minLength: 0)
                }
                Text(turn.text)
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                    .yapSubtitle(for: turn)
            }
            .padding(.vertical, 10)
        }
        .background(rail == .focused ? Color(.tertiarySystemFill) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { onSeek?() }
        .contextMenu {
            if let onPlay {
                Button(action: onPlay) {
                    Label("Play from Here", systemImage: "play")
                }
            }
            if let onCopy {
                Button(action: onCopy) {
                    Label("Copy", systemImage: "doc.on.doc")
                }
            }
            if let onRenameSpeaker {
                Button(action: onRenameSpeaker) {
                    Label("Rename Speaker…", systemImage: "pencil")
                }
            }
            ShareLink(item: "\(turn.speaker): \(turn.text)")
            if let inChat { YapSendInChatButton(make: inChat) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(turn.speaker), \(stamp). \(turn.text)\(spokenSubtitle)")
        .accessibilityActions {
            if let onSeek { Button("Move Playhead Here", action: onSeek) }
            if let onPlay { Button("Play from Here", action: onPlay) }
            if let onRenameSpeaker {
                Button("Rename Speaker", action: onRenameSpeaker)
            }
        }
        .accessibilityIdentifier("meeting_turn_row")
    }

    private var speakerName: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(tint.fillColor)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(turn.speaker)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint.textColor(scheme))
        }
    }

    private var railColor: Color {
        switch rail {
        case .focused?: return Color.primary
        case .match?: return YapEditorialPalette.ochre
        case nil: return tint.fillColor.opacity(0.4)
        }
    }
}

/// Which rows of a transcript are on screen.
private final class YapRowsOnScreen {
    var ids = Set<UUID>()
}

// MARK: - A Photo In A Meeting

/// A whiteboard or a slide taken during the meeting: the photo, what it is, and what Yap
/// read in it.
struct MeetingVisualCard: View {
    let moment: YapVisualMoment
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(alignment: .top, spacing: 12) {
                YapVisualThumbnail(moment: moment, side: 72, cornerRadius: 10)
                    .yapMediaZoomSource(moment.id, group: "meeting", cornerRadius: 10)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Label(moment.kind.displayLabel, systemImage: moment.kind.symbolName)
                            .font(.subheadline.weight(.semibold))
                        Text(moment.capturedAt.formatted(date: .omitted, time: .shortened))
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    if let caption = moment.trimmedCaption {
                        Text(caption)
                            .font(.body)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    if let text = moment.trimmedOCRText {
                        Text(YapVisualOCRText.preview(text))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 2)
            }
            .padding(12)
            .meetingCard()
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows the photo")
        .accessibilityIdentifier("meeting_visual_card")
    }
}
