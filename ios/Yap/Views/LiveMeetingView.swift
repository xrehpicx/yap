import SwiftUI
import UIKit
import YapCore

/// The meeting being recorded, as a place to work in while it runs.
///
///   Header       the clock, the microphone's level, Pause and Stop
///   Title        tap it to change it; under it, where the audio goes
///   Transcript | Notes
///   Photos       the ones snapped in this meeting, in a row, as soon as they are taken
///   Action bar   + 12:34 (a timestamp into the notes), Bookmark, Snap
///
/// Stop saves the meeting and puts its page where this one was. What is in the notes
/// editor is saved first: the editor saves on a delay, and Stop does not wait for it.
///
/// Privacy Lock hides both halves, the notes as well as the transcript. The editor is
/// emptied the moment the lock comes on (`YapLiveMeetingNotesDraft`), after what was in it
/// has been saved, and reads the meeting's notes again when the lock goes off.
struct LiveMeetingView: View {
    @Binding var path: [YapMeetingsRoute]

    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var visual = YapVisualCaptureService.shared
    @Environment(\.colorScheme) private var scheme

    enum Tab: String, CaseIterable, Identifiable {
        case transcript = "Transcript"
        case notes = "Notes"

        var id: String { rawValue }
    }

    @State private var tab: Tab = .transcript
    @State private var titleDraft = ""
    @FocusState private var titleFocused: Bool
    @State private var notesDraft = YapLiveMeetingNotesDraft()
    @FocusState private var notesFocused: Bool
    @State private var saveNotesTask: Task<Void, Never>?
    /// The meeting this page is for (`activeMeeting?.id` when it was opened), kept so its
    /// notes are saved to it and its saved page can be opened once it has stopped.
    @State private var meetingID: UUID?
    /// The photo opened from the strip.
    @State private var viewingPhoto: YapVisualMoment?

    /// The meeting's own turns out of the whole timeline, and who has which color. Every
    /// letter typed into the notes draws the page again, and neither changes with it.
    private struct TurnsKey: Equatable {
        var timeline: [YapTranscriptTurn]
        var meetingID: UUID
    }

    private struct MeetingTurns {
        var turns: [YapTranscriptTurn]
        var tints: [String: YapSpeakerTint]
    }

    private struct RowKey: Equatable {
        var turn: YapTranscriptTurn
        var tint: YapSpeakerTint
        var stamp: String
    }

    @State private var turnsMemo = YapMemo<TurnsKey, MeetingTurns>()

    private var isPrivacyLocked: Bool {
        model.settings.privacyLockEnabled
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
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("live_meeting")
    }

    private func workspace(_ meeting: YapMeetingSession) -> some View {
        let key = TurnsKey(timeline: model.turns, meetingID: meeting.id)
        let said = turnsMemo.value(for: key) {
            let turns = key.timeline.filter { $0.sessionId == key.meetingID }
            return MeetingTurns(turns: turns, tints: YapSpeakerPalette.tints(for: turns.map(\.speaker)))
        }
        let marks = model.bookmarks.filter { $0.sessionId == meeting.id }.count
        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                header
                titleBlock(meeting)
                Picker("Section", selection: $tab) {
                    ForEach(Tab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("live_meeting_tabs")
            }
            .padding(.horizontal, YapEditorialPalette.margin)
            .padding(.top, 10)
            .padding(.bottom, 12)

            YapHairline(faint: true)

            photoStrip(for: meeting)

            switch tab {
            case .transcript:
                transcript(said.turns, tints: said.tints, start: meeting.startedAt)
            case .notes:
                notes
            }
        }
        .yapEditorialCanvas()
        .sheet(item: $viewingPhoto) { moment in
            YapVisualMomentDetailView(momentID: moment.id)
                .environmentObject(model)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            actionBar(marks: marks)
        }
        .toolbar {
            // Done is in the bar, not over the keyboard: there it would sit on the action bar.
            if titleFocused || notesFocused {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        titleFocused = false
                        notesFocused = false
                    }
                    .fontWeight(.semibold)
                    .accessibilityIdentifier("live_meeting_done")
                }
            }
        }
        .onChange(of: titleFocused) { _, focused in
            if !focused { commitTitle(meeting) }
        }
        .onChange(of: meeting.title) { _, title in
            if !titleFocused { titleDraft = title }
        }
        // "+ 12:34" writes into the notes from outside the editor.
        .onChange(of: meeting.notes) { _, stored in
            // Never over what is being typed, and never into a locked editor.
            notesDraft.adopt(stored: stored, isEditing: notesFocused)
        }
        .onDisappear {
            // Also when the meeting has just stopped: it is saved by its id, not by being
            // the one that is recorded.
            flushNotes()
        }
    }

    // MARK: - Photos

    /// The photos snapped in this meeting, newest first, between the tabs and what they
    /// show. A photo is here the moment it is taken, as it is in the Ambient timeline.
    /// Nothing at all before the first one, and nothing while Privacy Lock is on: a
    /// whiteboard is as much what was said in the meeting as its transcript is.
    @ViewBuilder
    private func photoStrip(for meeting: YapMeetingSession) -> some View {
        let photos = isPrivacyLocked ? [] : visual.moments.filter { $0.meetingId == meeting.id }
        if !photos.isEmpty {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Label(photos.count == 1 ? "1 photo" : "\(photos.count) photos", systemImage: "camera")
                        .font(.yap(12, .medium, relativeTo: .caption1, limit: 1.2))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .accessibilityIdentifier("live_meeting_photo_count")
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(photos) { moment in
                                Button {
                                    viewingPhoto = moment
                                } label: {
                                    YapLiveMeetingPhotoThumbnail(moment: moment)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("\(moment.kind.displayLabel), \(moment.capturedAt.formatted(date: .omitted, time: .shortened))")
                                .accessibilityHint("Shows the photo")
                                .accessibilityIdentifier("live_meeting_photo")
                            }
                        }
                        .padding(.trailing, YapEditorialPalette.margin)
                    }
                }
                .padding(.leading, YapEditorialPalette.margin)
                .padding(.vertical, 8)

                YapHairline(faint: true)
            }
            .transition(.opacity)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("live_meeting_photo_strip")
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

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            YapTicker(anchor: model.meetingClockAnchor, isRunning: model.isMeetingClockRunning) { now in
                let elapsed = YapEditorialFormat.clock(model.meetingElapsed(at: now) ?? 0)
                HStack(spacing: 7) {
                    YapPulsingDot(isActive: !model.isMeetingPaused)
                    Text(elapsed)
                        .font(.yap(17, .semibold, mono: true, relativeTo: .headline, limit: 1.2))
                        .foregroundStyle(YapEditorialPalette.ink)
                }
                .padding(.horizontal, 11)
                .frame(minHeight: 36)
                .background(YapEditorialPalette.accent.opacity(scheme == .dark ? 0.18 : 0.12), in: Capsule())
                .overlay { Capsule().strokeBorder(YapEditorialPalette.accent.opacity(0.34), lineWidth: 0.6) }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(model.isMeetingPaused ? "Paused" : "Recording")
                .accessibilityValue(elapsed)
                .accessibilityIdentifier("live_meeting_clock")
            }

            YapObserving(model.levelMeter) { meter in
                YapLiveLevelBar(level: meter.level, isActive: !model.isMeetingPaused, segments: 12)
            }

            Spacer(minLength: 4)

            Button {
                YapHaptics.light()
                model.setMeetingPaused(!model.isMeetingPaused)
            } label: {
                Image(systemName: model.isMeetingPaused ? "play.fill" : "pause.fill")
                    .frame(width: 20)
            }
            .buttonStyle(YapMatteButtonStyle(height: 40))
            .accessibilityLabel(model.isMeetingPaused ? "Resume" : "Pause")
            .accessibilityIdentifier("meeting_pause_button")

            Button {
                YapHaptics.medium()
                // The notes first, and a title still being typed. Stop ends the meeting at
                // once, and the editor's own save would come after it, to a meeting that
                // is no longer recording.
                flushNotes()
                if titleFocused, let meeting = model.activeMeeting {
                    commitTitle(meeting)
                }
                model.toggleMeetingRecording()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "stop.fill")
                        .imageScale(.small)
                    Text("Stop")
                }
                .font(.yap(15, .semibold, relativeTo: .subheadline, limit: 1.2))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(minHeight: 40)
                .background(YapEditorialPalette.stop, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("End and Save Meeting")
            .accessibilityIdentifier("meeting_toggle_button")
        }
        .animation(.snappy(duration: 0.2), value: model.isMeetingPaused)
    }

    // MARK: - Title

    private func titleBlock(_ meeting: YapMeetingSession) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            TextField("Meeting title", text: $titleDraft)
                .font(.yap(22, .bold, relativeTo: .title2, limit: 1.3))
                .tracking(-0.4)
                .foregroundStyle(YapEditorialPalette.ink)
                .submitLabel(.done)
                .focused($titleFocused)
                .onSubmit { titleFocused = false }
                .accessibilityLabel("Meeting title")
                .accessibilityIdentifier("meeting_title_button")
            Text(routeCaption)
                .font(.yap(12, relativeTo: .caption1))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let message = model.ambientStatusMessage {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.yap(12, relativeTo: .caption1))
                    .foregroundStyle(YapTheme.danger)
            }
        }
    }

    private func commitTitle(_ meeting: YapMeetingSession) {
        let name = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty {
            titleDraft = meeting.title
        } else {
            model.renameActiveMeeting(name)
        }
    }

    /// Where the audio goes: this iPhone's own recognizer, or a paired Mac. What is true of
    /// the connection and nothing more.
    private var routeCaption: String {
        if model.isMeetingPaused { return "Paused · nothing is being recorded" }
        if let mac = model.ambientStreamingMacName {
            return "Streaming to \(mac) over your own network"
        }
        switch model.effectiveSpeechEngine {
        case .parakeetLocal: return "On device · Parakeet · never uploaded"
        case .appleOnDevice: return "On device · Apple Speech · never uploaded"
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
    private func transcript(
        _ turns: [YapTranscriptTurn], tints: [String: YapSpeakerTint], start: Date
    ) -> some View {
        if isPrivacyLocked {
            lockedPlaceholder(
                "The meeting is still being recorded. Its transcript is on its page once the lock is off.",
                identifier: "live_meeting_locked"
            )
        } else {
            ScrollViewReader { scroller in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(turns) { turn in
                            let key = RowKey(
                                turn: turn,
                                tint: YapSpeakerPalette.tint(for: turn.speaker, in: tints),
                                stamp: YapEditorialFormat.clock(turn.timestamp.timeIntervalSince(start))
                            )
                            YapStable(key) {
                                MeetingTurnRow(
                                    turn: turn, tint: key.tint, stamp: key.stamp,
                                    onCopy: { model.copyToClipboard(turn.text) }
                                )
                            }
                        }
                        // What is being said has no words yet: it is written down when the
                        // sentence ends.
                        HStack(spacing: 8) {
                            YapAmbientCaret(animate: !model.isMeetingPaused)
                            Text(model.isMeetingPaused
                                ? "Paused"
                                : (turns.isEmpty ? "Listening. What's said shows up here." : "Listening…"))
                                .font(.yap(15, relativeTo: .subheadline))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.leading, 12)
                        .padding(.vertical, 14)
                        .id(Self.bottomAnchor)
                        .accessibilityIdentifier("live_meeting_provisional")
                    }
                    .padding(.horizontal, YapEditorialPalette.margin - 12)
                    .padding(.trailing, 12)
                }
                .onChange(of: turns.count) { _, _ in
                    withAnimation(.snappy(duration: 0.25)) {
                        scroller.scrollTo(Self.bottomAnchor, anchor: .bottom)
                    }
                }
                .onAppear {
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
                YapTicker(anchor: model.meetingClockAnchor, isRunning: model.isMeetingClockRunning) { now in
                    Text("Notes for this meeting. Tap + \(YapEditorialFormat.clock(model.meetingElapsed(at: now) ?? 0)) below to start a line at the current time.")
                }
                .font(.yap(16, relativeTo: .body))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, YapEditorialPalette.margin + 5)
                .padding(.vertical, 18)
                .allowsHitTesting(false)
            }
            TextEditor(text: $notesDraft.text)
                .font(.yap(16, relativeTo: .body))
                .scrollContentBackground(.hidden)
                .focused($notesFocused)
                .padding(.horizontal, YapEditorialPalette.margin)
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

    // MARK: - Action Bar

    private func actionBar(marks: Int) -> some View {
        HStack(spacing: 8) {
            Button {
                // What is typed and not yet saved goes in first, so the stamp lands after it.
                flushNotes()
                let stamped = model.stampActiveMeetingNotes()
                // Under Privacy Lock the stamp is on the meeting and the editor stays shut.
                guard !isPrivacyLocked, !notesDraft.isSealed, let stamped else { return }
                notesDraft.text = stamped
                tab = .notes
                notesFocused = true
            } label: {
                YapTicker(anchor: model.meetingClockAnchor, isRunning: model.isMeetingClockRunning) { now in
                    Label {
                        Text(YapEditorialFormat.clock(model.meetingElapsed(at: now) ?? 0))
                            .font(.yap(14, .medium, mono: true, relativeTo: .subheadline, limit: 1.2))
                    } icon: {
                        Image(systemName: "plus")
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(YapMatteButtonStyle(height: 44))
            .accessibilityLabel("Add timestamp to notes")
            .accessibilityIdentifier("live_meeting_stamp_button")

            Button {
                model.markMoment()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: marks > 0 ? "bookmark.fill" : "bookmark")
                    Text("Bookmark")
                    if marks > 0 {
                        Text("\(marks)")
                            .font(.yap(12, .semibold, mono: true, relativeTo: .caption1, limit: 1.2))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(YapEditorialPalette.ink.opacity(0.1), in: Capsule())
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(YapMatteButtonStyle(height: 44))
            .accessibilityLabel(marks > 0 ? "Bookmark, \(marks) so far" : "Bookmark")
            .accessibilityIdentifier("ambient_mark_moment_button")

            Button {
                visual.openCamera(from: .meetingsTab)
            } label: {
                Label("Snap", systemImage: "camera.viewfinder")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(YapMatteButtonStyle(height: 44))
            .accessibilityLabel("Snap Whiteboard")
            .accessibilityIdentifier("live_meeting_snap_button")
        }
        .padding(.horizontal, YapEditorialPalette.margin)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(.bar)
        .overlay(alignment: .top) { YapHairline() }
    }
}

/// A photo in the live meeting's strip: 56 by 44 points, the shape of a whiteboard.
private struct YapLiveMeetingPhotoThumbnail: View {
    let moment: YapVisualMoment

    @State private var image: UIImage?

    init(moment: YapVisualMoment) {
        self.moment = moment
        _image = State(initialValue: YapVisualImageLoader.shared.memoryImage(
            filename: moment.imageFilename, maxPixel: YapVisualThumbnail.pixelSize
        ))
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        VibePaletteGradient(palette: moment.displayPalette)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .transition(.opacity)
                }
            }
            .frame(width: 56, height: 44)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
            }
            .contentShape(shape)
            .task(id: moment.imageFilename) {
                // The size every small photo in Yap is decoded at, so it is decoded once.
                let loaded = await YapVisualImageLoader.shared.image(
                    filename: moment.imageFilename, maxPixel: YapVisualThumbnail.pixelSize
                )
                guard !Task.isCancelled, loaded !== image else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    image = loaded
                }
            }
    }
}
