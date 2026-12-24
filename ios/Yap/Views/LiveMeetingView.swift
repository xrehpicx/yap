import SwiftUI
import UIKit
import YapCore

/// The meeting being recorded, as a deck to work at while it runs, in the housing chosen
/// in Settings.
///
///   Head         the platter or the screen: the clock and the microphone's level
///   Title        tap it to change it; under it, the Mac the audio goes to, if it does
///   Transcript | Notes, and + Note (a line of the notes at the time on the clock)
///   Attachments  the photos and clips taken in this meeting, as soon as they are taken
///   Transport    Stop, Pause, Mark, Camera
///
/// Stop saves the meeting and puts its page where this one was. What is in the notes
/// editor is saved first: the editor saves on a delay, and Stop does not wait for it.
///
/// While the title or the notes are being typed, the head, the visuals and the transport
/// make way for the keyboard: a slim bar keeps the clock.
///
/// Privacy Lock hides both halves, the notes as well as the transcript. The editor is
/// emptied the moment the lock comes on (`YapLiveMeetingNotesDraft`), after what was in it
/// has been saved, and reads the meeting's notes again when the lock goes off.
struct LiveMeetingView: View {
    @Binding var path: [YapMeetingsRoute]

    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var visual = YapVisualCaptureService.shared

    enum Tab: String, CaseIterable, Identifiable {
        case transcript = "Transcript"
        case notes = "Notes"

        var id: String { rawValue }
    }

    @State private var tab: Tab = .transcript
    @State private var titleDraft = ""
    @FocusState private var titleFocused: Bool
    /// Something was typed in the title since it was tapped, or Return was pressed.
    @State private var titleTyped = false
    @State private var notesDraft = YapLiveMeetingNotesDraft()
    @FocusState private var notesFocused: Bool
    @State private var saveNotesTask: Task<Void, Never>?
    /// The meeting this page is for (`activeMeeting?.id` when it was opened), kept so its
    /// notes are saved to it and its saved page can be opened once it has stopped.
    @State private var meetingID: UUID?
    /// The photo opened from the strip.
    @State private var viewingPhoto: YapVisualMoment?

    /// "Knock Twice to Mark", switched on in the page's menu.
    @AppStorage(YapKnockToKeep.settingKey) private var marksOnKnock = false
    @State private var knocks = YapKnockToKeep()
    @Environment(\.scenePhase) private var scenePhase

    private var isPrivacyLocked: Bool {
        model.settings.privacyLockEnabled
    }

    private var listensForKnocks: Bool {
        YapKnockListening.isAllowed(
            isSwitchedOn: marksOnKnock, isRecording: model.activeMeeting != nil, isPaused: model.isMeetingPaused,
            isPrivacyLocked: isPrivacyLocked, isSceneActive: scenePhase == .active)
    }

    private func listenForKnocks(_ isWanted: Bool) {
        knocks.listen(isWanted, isLocked: isPrivacyLocked) { [weak model] in _ = model?.markMoment() }
    }

    private static let bottomAnchor = "live-bottom"

    var body: some View {
        Group {
            if let meeting = model.activeMeeting {
                workspace(meeting)
            } else {
                // Stopped from somewhere else: its saved page takes this one's place.
                ContentUnavailableView(
                    "Meeting Saved",
                    systemImage: "checkmark.circle",
                    description: Text("It is in your Meetings.")
                )
                .yapEditorialCanvas()
            }
        }
        .navigationTitle("Live Meeting")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            YapDeckMeter.shared.watch()
            listenForKnocks(listensForKnocks)
            // The lock may have been switched while this tab was not on screen.
            syncPrivacyLock()
            // Once per meeting: coming back from the camera keeps what was typed.
            guard let meeting = model.activeMeeting, meetingID != meeting.id else { return }
            meetingID = meeting.id
            titleDraft = meeting.title
            notesDraft = YapLiveMeetingNotesDraft(stored: meeting.notes, isLocked: isPrivacyLocked)
        }
        .onChange(of: isPrivacyLocked) { _, _ in
            syncPrivacyLock()
        }
        .onChange(of: model.activeMeeting?.id) { _, active in
            guard active == nil, let meetingID else { return }
            // Stopped from somewhere else, the Live Activity say, with a line just typed.
            flushNotes()
            path = [.meeting(YapMeetingLibrary.localID(meetingID))]
        }
        .onChange(of: listensForKnocks, initial: true) { _, isWanted in listenForKnocks(isWanted) }
        // On a stand or on power the page stays readable, and face-down the screen is dark.
        .yapScreenAwake(.init(isRecording: model.activeMeeting != nil && !model.isMeetingHeld))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("live_meeting")
    }

    /// The title or the notes are being typed: the keyboard is up.
    private var isTyping: Bool {
        titleFocused || notesFocused
    }

    private func workspace(_ meeting: YapMeetingSession) -> some View {
        let turns = model.turns.filter { $0.sessionId == meeting.id }
        let marks = model.bookmarks.filter { $0.sessionId == meeting.id }.count
        let deck = model.deck
        return GeometryReader { geo in
            VStack(spacing: 0) {
                // Nor is there room for the head over the transcript on the shortest iPhones.
                if isTyping || geo.size.height < 560 {
                    YapLiveMeetingCompactHead(deck: deck, isPaused: model.isMeetingHeld)
                        .transition(.opacity)
                } else {
                    YapLiveMeetingHead(
                        deck: deck,
                        isPaused: model.isMeetingHeld,
                        speakers: isPrivacyLocked ? nil : Set(turns.map(\.speaker)).count,
                        isLocked: isPrivacyLocked,
                        turnOffsets: turns.map { $0.timestamp.timeIntervalSince(meeting.startedAt) },
                        height: geo.size.height
                    )
                    .transition(.opacity)
                }
                if model.isGhostPaused {
                    YapGhostPausedBanner(isMeeting: true)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                }
                titleBlock(meeting, deck: deck)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                HStack(spacing: 10) {
                    Picker("Section", selection: $tab) {
                        ForEach(Tab.allCases) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("live_meeting_tabs")
                    if tab == .transcript, !isPrivacyLocked, YapAppleOfflineTranslator.isSupported {
                        YapSubtitleToggle()
                    }
                    stampButton(deck: deck)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 10)

                YapDeckSeam(deck: deck)

                Group {
                    switch tab {
                    case .transcript:
                        transcript(turns, start: meeting.startedAt)
                    case .notes:
                        notes
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(deck.style == .alabaster ? Color(hex: 0xF6F6F4) : deck.panel)

                if !isTyping {
                    YapDeckSeam(deck: deck)
                    photoStrip(for: meeting)
                    transport(marks: marks, deck: deck)
                }
            }
            .background(deck.chassis.ignoresSafeArea())
        }
        .yapDeckSurface(deck)
        .yapDeckBars(deck)
        .yapDeckTabBar(deck)
        .animation(.snappy(duration: 0.22), value: isTyping)
        .yapMediaViewer($viewingPhoto.viewerRequest("live") { moment in
            moment.meetingId.map { .meeting($0) } ?? .single(moment.id)
        }, model: model)
        .toolbar {
            // Done is in the bar, not over the keyboard: there it would sit on the notes.
            if isTyping {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        titleFocused = false
                        notesFocused = false
                    }
                    .fontWeight(.semibold)
                    .accessibilityIdentifier("live_meeting_done")
                }
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        // Not a Toggle: Yap's own switch style is not one a menu can use.
                        Button {
                            marksOnKnock.toggle()
                        } label: {
                            Label("Knock Twice to Mark", systemImage: marksOnKnock ? "checkmark" : "hand.tap")
                        }
                        .accessibilityValue(marksOnKnock ? "On" : "Off")
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .accessibilityLabel("More")
                    .accessibilityIdentifier("live_meeting_menu")
                }
            }
        }
        .onChange(of: titleFocused) { _, focused in
            if !focused { commitTitle(meeting) }
            titleTyped = false
        }
        .onChange(of: titleDraft) { _, _ in
            if titleFocused { titleTyped = true }
        }
        .onChange(of: meeting.title) { _, title in
            if !titleFocused { titleDraft = title }
        }
        // "+ Note" writes into the notes from outside the editor.
        .onChange(of: meeting.notes) { _, stored in
            // Never over what is being typed, and never into a locked editor.
            notesDraft.adopt(stored: stored, isEditing: notesFocused)
        }
        .onDisappear {
            listenForKnocks(false)
            // Also when the meeting has just stopped: it is saved by its id, not by being
            // the one that is recorded.
            flushNotes()
            YapDeckMeter.shared.unwatch()
        }
    }

    // MARK: - Attachments

    /// The photos and clips taken in this meeting, oldest first, between what the tabs show
    /// and the transport. One is here the moment it is taken, as it is in the Ambient
    /// timeline, and the newest is outlined while it is new. Nothing at all before the
    /// first one: the transcript has the room. Nor while Privacy Lock is on: a whiteboard is
    /// as much what was said in the meeting as its transcript is.
    @ViewBuilder
    private func photoStrip(for meeting: YapMeetingSession) -> some View {
        let deck = model.deck
        let photos = isPrivacyLocked || visual.isPrivacyLocked ? [] : visual.moments.filter { $0.meetingId == meeting.id }
        if !photos.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    YapDeckLegend("Attachments", size: 13, color: deck.ink2)
                    YapDeckLegend("\(photos.count)", size: 13, color: deck.ink3, weight: .regular)
                        .accessibilityIdentifier("live_meeting_photo_count")
                }
                .padding(.horizontal, 16)
                ScrollViewReader { scroller in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: 8) {
                            // Oldest first: the one just taken is at the end.
                            ForEach(photos.reversed()) { moment in
                                Button {
                                    viewingPhoto = moment
                                } label: {
                                    YapLiveMeetingVisualTile(
                                        deck: deck, moment: moment,
                                        stamp: YapEditorialFormat.clock(moment.capturedAt.timeIntervalSince(meeting.startedAt)),
                                        isFresh: moment.id == photos.first?.id
                                    )
                                }
                                .buttonStyle(YapDeckPressStyle())
                                .accessibilityLabel("\(moment.displayLabel), \(moment.capturedAt.formatted(date: .omitted, time: .shortened))")
                                .accessibilityHint(moment.isVideo ? "Shows the clip" : "Shows the photo")
                                .accessibilityIdentifier("live_meeting_photo")
                                .id(moment.id)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                    .onChange(of: photos.first?.id, initial: true) { _, newest in
                        guard let newest else { return }
                        withAnimation(.snappy(duration: 0.25)) {
                            scroller.scrollTo(newest, anchor: .trailing)
                        }
                    }
                    .yapFollowsViewer { scroller.scrollTo($0) }
                }
            }
            .padding(.top, 10)
            .padding(.bottom, 10)
            .transition(.opacity)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("live_meeting_photo_strip")
            YapDeckSeam(deck: deck)
        }
    }

    // MARK: - Saving The Notes

    /// Writes what is in the editor to the meeting, now, and drops the delayed save.
    /// Nothing is written while Privacy Lock is on: the editor is empty then, and that is
    /// not what the notes are.
    private func flushNotes() {
        saveNotesTask?.cancel()
        saveNotesTask = nil
        guard let meetingID, let text = notesDraft.textToSave else { return }
        model.saveMeetingNotes(text, forSessionID: meetingID)
    }

    /// Brings the editor in line with Privacy Lock. Coming on: what was typed is saved,
    /// then taken out of the editor, so nothing of it stays in this view. Going off: the
    /// meeting's notes are read again.
    private func syncPrivacyLock() {
        if isPrivacyLocked {
            guard !notesDraft.isSealed else { return }
            flushNotes()
            _ = notesDraft.seal()
            notesFocused = false
        } else if notesDraft.isSealed, let meeting = model.activeMeeting, meeting.id == meetingID {
            // Only for the meeting this page is for, while it is still being recorded. An
            // editor opened on nothing would be saved over the notes of one that stopped.
            notesDraft.unseal(stored: meeting.notes)
        }
    }

    // MARK: - Title

    private func titleBlock(_ meeting: YapMeetingSession, deck: YapDeck) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            TextField("Meeting title", text: $titleDraft)
                .font(.yap(19, .bold, relativeTo: .title3, limit: 1.25))
                .tracking(-0.3)
                .foregroundStyle(deck.ink)
                .submitLabel(.done)
                .focused($titleFocused)
                .onSubmit {
                    titleTyped = true
                    titleFocused = false
                }
                .accessibilityLabel("Meeting title")
                .accessibilityIdentifier("meeting_title_button")
            if !isTyping {
                YapLiveMicButton(deck: deck, isHeld: model.isMeetingPaused, isMuted: model.isMeetingMicMuted)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Only when it leaves this iPhone.
            if let mac = model.ambientStreamingMacName {
                YapDeckLegend("Streaming to \(mac)", size: 13, color: deck.ink2, weight: .regular, fitted: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("live_meeting_route")
            }
            if let message = model.ambientStatusMessage {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.yap(12, relativeTo: .caption1))
                    .foregroundStyle(YapTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func commitTitle(_ meeting: YapMeetingSession) {
        let name = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty {
            titleDraft = meeting.title
        } else if titleTyped || name != meeting.title {
            // Only tapped and left, it stays Yap's to replace. Typed again, it is theirs.
            model.renameActiveMeeting(name)
        }
    }

    // MARK: - Transcript

    /// What either half shows while Privacy Lock is on: nothing that was said or written.
    private func lockedPlaceholder(_ detail: String, identifier: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "lock.fill")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("Hidden by Privacy Lock")
                .font(.yap(16, .semibold, relativeTo: .headline))
            Text(detail)
                .font(.yap(14, relativeTo: .subheadline))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }

    @ViewBuilder
    private func transcript(_ turns: [YapTranscriptTurn], start: Date) -> some View {
        if isPrivacyLocked {
            lockedPlaceholder(
                "The meeting is still being recorded. Its transcript is on its page once the lock is off.",
                identifier: "live_meeting_locked"
            )
        } else {
            let deck = model.deck
            let tints = YapSpeakerPalette.tints(for: turns.map(\.speaker))
            ScrollViewReader { scroller in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 11) {
                        ForEach(turns) { turn in
                            YapDeckTurnRow(
                                deck: deck,
                                time: YapEditorialFormat.clock(turn.timestamp.timeIntervalSince(start)),
                                name: turn.speaker,
                                nameColor: deck.voice(YapSpeakerPalette.tint(for: turn.speaker, in: tints)),
                                text: turn.text,
                                // The newest is the brightest; what came before recedes.
                                dim: turn.id != turns.last?.id
                            )
                            .yapSubtitle(for: turn, size: 13.5, ink: deck.ink2)
                            .contextMenu {
                                Button {
                                    model.copyToClipboard(turn.text)
                                } label: {
                                    Label("Copy", systemImage: "doc.on.doc")
                                }
                            }
                            .accessibilityIdentifier("meeting_turn_row")
                        }
                        // What is being said has no words yet: it is written down when the
                        // sentence ends.
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            TimelineView(YapDeckTick.second) { context in
                                YapDeckTimeStamp(
                                    deck: deck,
                                    time: YapEditorialFormat.clock(model.meetingElapsed(at: context.date) ?? 0),
                                    lit: !model.isMeetingHeld
                                )
                            }
                            Text("\(Text(model.isMeetingHeld ? (model.isMeetingMicMuted ? "Muted" : "Paused") : (turns.isEmpty ? "Listening. What's said shows up here." : "Listening")).foregroundStyle(deck.ink2))\(Text(model.isMeetingHeld ? "" : " ▍").foregroundStyle(YapDeckInk.orange))")
                                .font(.yap(14.5, relativeTo: .subheadline, limit: 1.25))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        // Its margin goes with it, or following it would leave the line on
                        // the edge.
                        .padding(.bottom, 12)
                        .id(Self.bottomAnchor)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("live_meeting_provisional")
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                }
                .onChange(of: turns.count) { _, _ in
                    withAnimation(.snappy(duration: 0.25)) {
                        scroller.scrollTo(Self.bottomAnchor, anchor: .bottom)
                    }
                }
                .onAppear {
                    scroller.scrollTo(Self.bottomAnchor, anchor: .bottom)
                }
                // The first photo, or the keyboard, takes room from under it: the newest
                // line stays the one in view.
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { _ in
                    scroller.scrollTo(Self.bottomAnchor, anchor: .bottom)
                }
            }
        }
    }

    // MARK: - Notes

    @ViewBuilder
    private var notes: some View {
        // The lock itself, and the editor having been emptied for it: either is enough,
        // so the editor is never shown empty over notes it does not hold.
        if isPrivacyLocked || notesDraft.isSealed {
            lockedPlaceholder(
                "Your notes are kept with the meeting. They can be read and added to once the lock is off.",
                identifier: "live_meeting_notes_locked"
            )
        } else {
            notesEditor
        }
    }

    private var notesEditor: some View {
        ZStack(alignment: .topLeading) {
            if notesDraft.text.isEmpty {
                Text("Notes for this meeting. Tap + Note to start a line at the current time.")
                    .font(.yap(16, relativeTo: .body))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 21)
                    .padding(.vertical, 18)
                    .allowsHitTesting(false)
            }
            TextEditor(text: $notesDraft.text)
                .font(.yap(16, relativeTo: .body))
                .scrollContentBackground(.hidden)
                .focused($notesFocused)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .accessibilityLabel("Meeting notes")
                .accessibilityIdentifier("live_meeting_notes")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: notesDraft.text) { _, _ in
            saveNotesTask?.cancel()
            saveNotesTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                // Whatever the editor holds by then, and nothing if it was locked since.
                flushNotes()
            }
        }
    }

    // MARK: - Transport

    /// "+ Note": starts a line of the notes at the time on the meeting's clock.
    private func stampButton(deck: YapDeck) -> some View {
        Button {
            YapHaptics.light()
            // What is typed and not yet saved goes in first, so the stamp lands after it.
            flushNotes()
            let stamped = model.stampActiveMeetingNotes()
            // Under Privacy Lock the stamp is on the meeting and the editor stays shut.
            guard !isPrivacyLocked, !notesDraft.isSealed, let stamped else { return }
            notesDraft.text = stamped
            tab = .notes
            notesFocused = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "plus").font(.system(size: 10, weight: .bold))
                Text("Note").font(.deckUI(13, .semibold))
            }
            .foregroundStyle(deck.keyInk)
            .padding(.horizontal, 11)
            .frame(height: 32)
            .background(
                Capsule().fill(LinearGradient(colors: [deck.keyTop, deck.keyBottom], startPoint: .top, endPoint: .bottom))
            )
            .overlay(
                Capsule().strokeBorder(
                    LinearGradient(colors: [Color.white.opacity(deck.dark ? 0.2 : 0.9), .clear], startPoint: .top, endPoint: .center),
                    lineWidth: 1)
            )
            .shadow(color: .black.opacity(deck.dark ? 0.5 : 0.16), radius: 1.5, y: 1.5)
            .fixedSize()
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(YapDeckPressStyle())
        .accessibilityLabel("Add timestamp to notes")
        .accessibilityIdentifier("live_meeting_stamp_button")
    }

    /// Stop: the notes first, and a title still being typed. Stop ends the meeting at
    /// once, and the editor's own save would come after it, to a meeting that is no
    /// longer recording.
    private func stopMeeting() {
        YapHaptics.medium()
        flushNotes()
        if titleFocused, let meeting = model.activeMeeting {
            commitTitle(meeting)
        }
        model.toggleMeetingRecording()
    }

    private func togglePause() {
        model.setMeetingPaused(!model.isMeetingPaused)
    }

    /// Stop, Pause, Mark, Camera: the same four on every housing.
    private func transport(marks: Int, deck: YapDeck) -> some View {
        let keys = [
            YapDeckKey(
                id: "meeting_toggle_button",
                label: "Stop",
                symbol: "stop.fill",
                tone: .orange,
                accessibilityLabel: "End and Save Meeting",
                action: stopMeeting
            ),
            YapDeckKey(
                id: "meeting_pause_button",
                label: model.isMeetingPaused ? "Resume" : "Pause",
                symbol: model.isMeetingPaused ? "play.fill" : "pause.fill",
                lamp: model.isMeetingPaused ? YapDeckInk.amber : nil,
                accessibilityLabel: model.isMeetingPaused ? "Resume" : "Pause",
                action: togglePause
            ),
            YapDeckKey(
                id: "ambient_mark_moment_button",
                label: "Mark",
                symbol: marks > 0 ? "bookmark.fill" : "bookmark",
                tone: deck.style == .teComposer ? .ivory : .plain,
                accessibilityLabel: "Bookmark",
                accessibilityValue: marks > 0 ? "\(marks) so far" : "",
                action: { model.markMoment() }
            ),
            YapDeckKey(
                id: "live_meeting_snap_button",
                label: "Camera",
                symbol: "camera",
                accessibilityLabel: "Snap Whiteboard",
                accessibilityHint: "Press and hold to record a clip",
                action: { visual.openCamera(from: .meetingsTab) },
                holdAction: { visual.openCamera(from: .meetingsTab, media: .video) }
            )
        ]
        return YapDeckKeyRow(deck: deck, keys: keys)
            .padding(.top, deck.style == .teComposer ? 10 : 12)
            .padding(.bottom, 10)
    }
}
