import AppKit
import SwiftUI

/// Native SwiftUI Meeting Notetaker workspace rendered directly inside Yap's Home left canvas:
/// - Sleek quick-start composer card (optional title, Online Call vs Room Mic, Auto/English/Hinglish)
/// - Full-width scrollable saved meeting library with crash-recovery badges and delete confirmation
/// - Live recording view with audio meters, auto-scrolling provisional transcript, and Granola-style Notes scratchpad
/// - Saved meeting detail view with inline title editing, speaker filter/rename chips (auto-focused + Esc cancel),
///   search with match count, hover-to-copy turns, Notes tab, and Markdown copy / Finder reveal
struct HomeNotetakerView: View {
    @ObservedObject var store: AppStore
    @Environment(\.colorScheme) private var scheme

    private enum LivePane: String, CaseIterable {
        case transcript = "Live Transcript"
        case notes = "Notes"
    }

    private enum DetailPane: String, CaseIterable {
        case transcript = "Transcript"
        case notes = "Notes"
    }

    @State private var newTitle = ""
    @State private var livePane: LivePane = .transcript
    @State private var detailPane: DetailPane = .transcript

    @State private var searchQuery = ""
    @State private var selectedSpeakerFilter: String? = nil

    @State private var editingSpeakerId: String? = nil
    @State private var editingSpeakerName = ""
    @State private var highlightedSuggestionIndex: Int = -1
    @FocusState private var speakerFieldFocused: Bool

    @State private var showingSpeakerProfiles = false
    @State private var selectedProfileName: String? = nil
    @State private var profileReturnMeetingId: String? = nil
    @State private var isCreatingNewProfile = false
    @State private var profileSearchQuery = ""
    @State private var profileDraftName = ""
    @State private var profileDraftRole = ""
    @State private var profileDraftNotes = ""
    @State private var profileMeetings: [MeetingSessionRecord] = []
    @State private var hoveredProfileId: String? = nil
    @State private var pendingDeleteProfileName: String? = nil

    @State private var editingTitle = false
    @State private var draftTitle = ""
    @FocusState private var titleFieldFocused: Bool

    @State private var pendingDeleteSession: MeetingSessionRecord? = nil
    @State private var hoveredMeetingId: String? = nil
    @State private var hoveredSegmentId: String? = nil

    private let speakerPalette: [Color] = [
        Palette.accent,
        Color(red: 0.28, green: 0.58, blue: 0.96),
        Color(red: 0.22, green: 0.74, blue: 0.50),
        Color(red: 0.68, green: 0.46, blue: 0.94),
        Color(red: 0.92, green: 0.60, blue: 0.18),
        Color(red: 0.88, green: 0.36, blue: 0.58),
        Color(red: 0.20, green: 0.70, blue: 0.76),
    ]

    var body: some View {
        VStack(spacing: 0) {
            if store.meetingSystemAudioWarning && store.isRecordingMeeting {
                permissionWarningBanner
            }

            if store.isRecordingMeeting && (store.selectedMeetingId == nil || store.selectedMeetingId == store.activeMeetingId) && !showingSpeakerProfiles {
                liveRecordingCanvas
            } else if showingSpeakerProfiles {
                if selectedProfileName != nil || isCreatingNewProfile {
                    speakerProfileEditorCanvas
                } else {
                    speakerProfilesListCanvas
                }
            } else if let doc = store.selectedMeetingDocument {
                meetingDetailCanvas(doc)
            } else if let selId = store.selectedMeetingId,
                      let rec = store.meetingSessions.first(where: { $0.id == selId })
            {
                if rec.status == .finalizing {
                    finalizingCanvas(rec)
                } else {
                    interruptedCanvas(rec)
                }
            } else {
                libraryCanvas
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            store.reloadMeetings()
        }
        .alert(
            "Delete meeting note?",
            isPresented: Binding(
                get: { pendingDeleteSession != nil },
                set: { if !$0 { pendingDeleteSession = nil } }
            ),
            presenting: pendingDeleteSession
        ) { session in
            Button("Cancel", role: .cancel) { pendingDeleteSession = nil }
            Button("Delete", role: .destructive) {
                store.onDeleteMeeting?(session.id)
                pendingDeleteSession = nil
            }
        } message: { session in
            Text("“\(session.title)” along with its recorded audio, transcript, and notes will be permanently removed from this Mac.")
        }
        .alert(
            "Delete speaker profile?",
            isPresented: Binding(
                get: { pendingDeleteProfileName != nil },
                set: { if !$0 { pendingDeleteProfileName = nil } }
            ),
            presenting: pendingDeleteProfileName
        ) { profileName in
            Button("Cancel", role: .cancel) { pendingDeleteProfileName = nil }
            Button("Delete", role: .destructive) {
                store.onDeleteSpeakerProfile?(profileName)
                if selectedProfileName?.caseInsensitiveCompare(profileName) == .orderedSame {
                    selectedProfileName = nil
                    isCreatingNewProfile = false
                }
                pendingDeleteProfileName = nil
            }
        } message: { profileName in
            Text("“\(profileName)” and their saved voiceprint will be removed. Existing meeting transcripts keep their labels.")
        }
    }

    // MARK: - Home Library & Quick-Start Composer

    private var libraryCanvas: some View {
        VStack(alignment: .leading, spacing: 0) {
            composerCard
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, store.meetingModelsReady ? 10 : 8)

            if !store.meetingModelsReady {
                meetingSetupBanner
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
            }

            let savedSessions = store.meetingSessions.filter {
                $0.id != store.activeMeetingId && $0.status != .recording
            }

            if savedSessions.isEmpty {
                emptyLibraryState
            } else {
                HStack(spacing: 6) {
                    Text("MEETINGS")
                        .font(.system(size: 10.5, weight: .semibold))
                        .tracking(0.5)
                        .foregroundStyle(.secondary)
                    Text("\(savedSessions.count)")
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                    Spacer()
                    if store.isFinalizingMeeting {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.mini)
                            Text(store.meetingStatusMessage ?? "Finalizing…")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Button {
                        openSpeakerProfilesList(returnToMeetingId: nil)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "person.2")
                                .font(.system(size: 10, weight: .semibold))
                            Text("Speakers")
                                .font(.system(size: 10.5, weight: .medium))
                            if !store.speakerProfiles.isEmpty {
                                Text("\(store.speakerProfiles.count)")
                                    .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(ChipButtonStyle(selected: false))
                    .help("View and edit saved speaker profiles & voiceprints")
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 6)

                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(savedSessions) { session in
                            meetingLibraryRow(session)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var composerCard: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "note.text")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)

                TextField("New meeting note…", text: $newTitle)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .onSubmit { startMeeting() }

                Button {
                    startMeeting()
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(Palette.ink(.light))
                            .frame(width: 6, height: 6)
                        Text("Record")
                    }
                }
                .buttonStyle(MatteButtonStyle(prominent: true))
                .disabled(store.isFinalizingMeeting)
                .help(
                    store.meetingHotkeyDisplay.map { "Start recording a meeting (\($0))" }
                        ?? "Start recording a meeting (set a shortcut in Settings → Hotkey)"
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Rectangle()
                .fill(Surface.faintHairline(scheme))
                .frame(height: 0.5)

            HStack(spacing: 6) {
                Button("Online Call") {
                    store.updateConfig { $0.meetingCaptureMode = .dualChannel }
                }
                .buttonStyle(ChipButtonStyle(selected: store.config.meetingCaptureMode == .dualChannel))
                .help("Captures both your microphone ('You') and system meeting audio")

                Button("Room Mic") {
                    store.updateConfig { $0.meetingCaptureMode = .singleMic }
                }
                .buttonStyle(ChipButtonStyle(selected: store.config.meetingCaptureMode == .singleMic))
                .help("Captures a single shared microphone for in-person meetings")

                Spacer(minLength: 4)

                Menu {
                    Button {
                        store.updateConfig { $0.meetingLanguage = .auto }
                    } label: {
                        languageMenuItem("Auto", selected: store.config.meetingLanguage == .auto)
                    }
                    Button {
                        store.updateConfig { $0.meetingLanguage = .english }
                    } label: {
                        languageMenuItem("English", selected: store.config.meetingLanguage == .english)
                    }
                    Button {
                        store.updateConfig { $0.meetingLanguage = .multilingual }
                    } label: {
                        languageMenuItem("Hinglish / Multi", selected: store.config.meetingLanguage == .multilingual)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "globe")
                            .font(.system(size: 10))
                        Text(languageLabel(store.config.meetingLanguage))
                            .font(.system(size: 11, weight: .medium))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 8.5))
                            .foregroundStyle(.tertiary)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .frame(height: 21)
                    .background(
                        RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                            .fill(Surface.control(scheme))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                            .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
                    )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .tint(.secondary)
                .fixedSize()
                .help("English uses fast Core ML. Hinglish / Multi uses Qwen3-ASR for code-switched speech.")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
        }
        .background(shape.fill(Surface.card(scheme)))
        .clipShape(shape)
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
        .shadow(color: .black.opacity(scheme == .dark ? 0.22 : 0.06), radius: 6, y: 2)
    }

    private func meetingLibraryRow(_ session: MeetingSessionRecord) -> some View {
        let hovered = hoveredMeetingId == session.id
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return HStack(spacing: 10) {
            Image(systemName: session.captureMode == .dualChannel ? "person.2.wave.2" : "mic")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Surface.control(scheme))
                )

            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 6) {
                    Text(session.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                    if session.status == .finalizing {
                        statusPill("Finalizing", color: Palette.accent)
                    } else if session.status == .interrupted {
                        statusPill("Recover", color: .orange)
                    }
                }
                HStack(spacing: 5) {
                    Text(MeetingFormatting.clock(session.durationSeconds))
                        .monospacedDigit()
                    Text("·")
                    Text("\(session.speakerCount) \(session.speakerCount == 1 ? "speaker" : "speakers")")
                    if session.wordCount > 0 {
                        Text("·")
                        Text("\(session.wordCount) words")
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 4)

            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
                .opacity(hovered ? 1 : 0.45)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            shape.fill(hovered ? Surface.wash(scheme) : Color.clear)
        )
        .overlay(
            shape.strokeBorder(hovered ? Surface.faintHairline(scheme) : Color.clear, lineWidth: 0.5)
        )
        .contentShape(shape)
        .onHover { hoveredMeetingId = $0 ? session.id : (hoveredMeetingId == session.id ? nil : hoveredMeetingId) }
        .onTapGesture {
            openMeeting(session.id)
        }
        .contextMenu {
            if session.status != .recording && session.status != .finalizing {
                if session.status == .interrupted || session.status == .failed {
                    Button("Recover & Finalize") {
                        store.onRefinalizeMeeting?(session.id)
                    }
                } else {
                    Button("Re-finalize Transcript") {
                        store.onRefinalizeMeeting?(session.id)
                    }
                }
            }
            Button("Reveal in Finder") {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: session.directoryPath)
            }
            if session.status != .recording && session.status != .finalizing {
                Divider()
                Button("Delete Meeting…", role: .destructive) {
                    pendingDeleteSession = session
                }
            }
        }
    }

    private var emptyLibraryState: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "waveform.and.person.filled")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.secondary.opacity(0.55))
            Text("No meeting notes yet")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.85))
            Text("Record a call or room meeting above. Full speaker diarization, transcript, and notes stay local on your Mac.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)
            if !store.speakerProfiles.isEmpty {
                Button {
                    openSpeakerProfilesList(returnToMeetingId: nil)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "person.2")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("Saved Speakers (\(store.speakerProfiles.count))")
                    }
                }
                .buttonStyle(ChipButtonStyle(selected: false))
                .padding(.top, 4)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 20)
    }

    // MARK: - Live Recording Canvas

    private var liveRecordingCanvas: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Compact live header
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 7, height: 7)
                    Text(MeetingFormatting.clock(store.meetingElapsedSeconds))
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.red.opacity(scheme == .dark ? 0.22 : 0.12), in: Capsule())

                VStack(alignment: .leading, spacing: 1) {
                    Text(store.meetingActiveTitle.isEmpty ? "Recording Meeting" : store.meetingActiveTitle)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                    Text(store.meetingStatusMessage ?? "Streaming safely to disk · full diarization runs on Stop")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                liveLevelMeters

                Button("Stop") {
                    store.onStopMeeting?()
                }
                .buttonStyle(MatteButtonStyle(prominent: true))
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 8)

            // Live pane switcher
            HStack(spacing: 5) {
                ForEach(LivePane.allCases, id: \.self) { pane in
                    Button(pane.rawValue) {
                        livePane = pane
                    }
                    .buttonStyle(ChipButtonStyle(selected: livePane == pane))
                }
                Spacer()
                Text(store.config.meetingCaptureMode == .dualChannel ? "Mic + Call" : "Room Mic")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)

            Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)

            if livePane == .transcript {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            if store.meetingLiveSegments.isEmpty {
                                Text("Listening… Live preview updates every few seconds while raw audio streams safely to disk.")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .padding(.top, 20)
                            }
                            ForEach(store.meetingLiveSegments) { seg in
                                VStack(alignment: .leading, spacing: 2.5) {
                                    HStack(spacing: 6) {
                                        Circle()
                                            .fill(seg.speakerId == "YOU" ? Palette.accent : speakerPalette[1])
                                            .frame(width: 6, height: 6)
                                        Text(seg.speakerLabel)
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(seg.speakerId == "YOU" ? Palette.accent : speakerPalette[1])
                                        Text(MeetingFormatting.clock(seg.start))
                                            .font(.system(size: 10.5).monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(seg.text)
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(.primary)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .id(seg.id)
                            }
                            Color.clear.frame(height: 1).id("live-bottom")
                        }
                        .padding(14)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onChange(of: store.meetingLiveSegments.count) {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo("live-bottom", anchor: .bottom)
                        }
                    }
                }
            } else {
                notesEditor(
                    text: Binding(
                        get: { store.activeMeetingNotes },
                        set: { next in
                            store.activeMeetingNotes = next
                            if let id = store.activeMeetingId {
                                store.onSaveMeetingNotes?(id, next)
                            }
                        }
                    ),
                    placeholder: "Jot quick bullets, decisions, or action items while on the call…"
                )
            }
        }
    }

    // MARK: - Saved Meeting Detail Canvas

    private func meetingDetailCanvas(_ doc: MeetingTranscriptDocument) -> some View {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let filteredSegments = doc.segments.filter { seg in
            if let spk = selectedSpeakerFilter, seg.speakerId != spk { return false }
            if !query.isEmpty {
                return seg.text.localizedCaseInsensitiveContains(query)
                    || doc.resolvedLabel(for: seg.speakerId).localizedCaseInsensitiveContains(query)
            }
            return true
        }

        return VStack(alignment: .leading, spacing: 0) {
            // Header row: Back + inline-editable Title + Copy + Overflow menu
            HStack(spacing: 6) {
                Button {
                    closeMeetingDetail()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("Meetings")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(QuietButtonStyle())

                Spacer(minLength: 4)

                Menu {
                    Button("Copy Transcript Only") {
                        store.onCopyText?(doc.renderMarkdown())
                    }
                    Button("Manage Speakers…") {
                        openSpeakerProfilesList(returnToMeetingId: doc.id)
                    }
                    Button("Reveal in Finder") {
                        let dir = MeetingStore.sessionDirectory(id: doc.id).path
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: dir)
                    }
                    Button("Re-finalize Transcript") {
                        store.onRefinalizeMeeting?(doc.id)
                    }
                    Divider()
                    Button("Delete Meeting…", role: .destructive) {
                        if let rec = store.meetingSessions.first(where: { $0.id == doc.id }) {
                            pendingDeleteSession = rec
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Surface.control(scheme))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
                        )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .tint(.secondary)
                .fixedSize()

                Button("Copy MD") {
                    store.onCopyText?(combinedMarkdown(for: doc, notes: store.selectedMeetingNotes))
                }
                .buttonStyle(MatteButtonStyle())
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 6)

            // Title (click to rename inline) + Metadata
            VStack(alignment: .leading, spacing: 2) {
                if editingTitle {
                    HStack(spacing: 6) {
                        TextField("Meeting title", text: $draftTitle)
                            .textFieldStyle(.plain)
                            .font(.system(size: 14.5, weight: .semibold))
                            .focused($titleFieldFocused)
                            .onSubmit { commitTitleRename(docId: doc.id) }
                            .onExitCommand { editingTitle = false }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Surface.control(scheme))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Palette.accent.opacity(0.6), lineWidth: 0.75)
                            )
                        Button("Save") { commitTitleRename(docId: doc.id) }
                            .buttonStyle(ChipButtonStyle(selected: true))
                        Button("Cancel") { editingTitle = false }
                            .buttonStyle(ChipButtonStyle(selected: false))
                    }
                } else {
                    HStack(spacing: 6) {
                        Text(doc.title)
                            .font(.system(size: 14.5, weight: .semibold))
                            .lineLimit(1)
                        Button {
                            draftTitle = doc.title
                            editingTitle = true
                            titleFieldFocused = true
                        } label: {
                            Image(systemName: "pencil")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                        .help("Rename meeting")
                    }
                }

                Text(
                    "\(MeetingFormatting.clock(doc.metrics.durationSeconds)) · "
                        + "\(doc.speakers.count) \(doc.speakers.count == 1 ? "speaker" : "speakers") · "
                        + "\(doc.metrics.wordCount) words · "
                        + "\(String(format: "%.1f×", doc.metrics.rtfx)) RT"
                )
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)

            // Pane switcher (Transcript | Notes) + Speaker chips
            HStack(spacing: 5) {
                ForEach(DetailPane.allCases, id: \.self) { pane in
                    Button(pane.rawValue) {
                        detailPane = pane
                    }
                    .buttonStyle(ChipButtonStyle(selected: detailPane == pane))
                }
                Spacer()
                if detailPane == .transcript && (!query.isEmpty || selectedSpeakerFilter != nil) {
                    Text("\(filteredSegments.count) of \(doc.segments.count)")
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 7)

            if detailPane == .transcript {
                // Speaker chips (filter + inline rename with autocomplete dropdown & profile navigation)
                if !doc.speakers.isEmpty {
                    let suggestions = SpeakerVoiceprintStore.suggestions(
                        matching: editingSpeakerName,
                        in: store.speakerProfiles,
                        limit: 6
                    )
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(doc.speakers.enumerated()), id: \.element.id) { idx, spk in
                                let color = speakerColor(index: idx, isYou: spk.isYou)
                                let active = selectedSpeakerFilter == spk.id
                                let label = doc.resolvedLabel(for: spk.id)
                                let matchedProfile = store.speakerProfiles.first {
                                    $0.name.caseInsensitiveCompare(label) == .orderedSame
                                }
                                if editingSpeakerId == spk.id {
                                    HStack(spacing: 4) {
                                        TextField("Speaker name", text: $editingSpeakerName)
                                            .textFieldStyle(.plain)
                                            .font(.system(size: 11))
                                            .frame(width: 110)
                                            .focused($speakerFieldFocused)
                                            .onChange(of: editingSpeakerName) { _, _ in
                                                highlightedSuggestionIndex = -1
                                            }
                                            .onKeyPress(.downArrow) {
                                                guard !suggestions.isEmpty else { return .ignored }
                                                highlightedSuggestionIndex = (highlightedSuggestionIndex + 1) % suggestions.count
                                                return .handled
                                            }
                                            .onKeyPress(.upArrow) {
                                                guard !suggestions.isEmpty else { return .ignored }
                                                if highlightedSuggestionIndex <= 0 {
                                                    highlightedSuggestionIndex = suggestions.count - 1
                                                } else {
                                                    highlightedSuggestionIndex -= 1
                                                }
                                                return .handled
                                            }
                                            .onKeyPress(.tab) {
                                                guard !suggestions.isEmpty else { return .ignored }
                                                let pickIdx = highlightedSuggestionIndex >= 0 && highlightedSuggestionIndex < suggestions.count
                                                    ? highlightedSuggestionIndex : 0
                                                editingSpeakerName = suggestions[pickIdx].name
                                                highlightedSuggestionIndex = -1
                                                return .handled
                                            }
                                            .onSubmit {
                                                if highlightedSuggestionIndex >= 0 && highlightedSuggestionIndex < suggestions.count {
                                                    commitSpeakerRename(
                                                        docId: doc.id,
                                                        speakerId: spk.id,
                                                        overrideName: suggestions[highlightedSuggestionIndex].name)
                                                } else {
                                                    commitSpeakerRename(docId: doc.id, speakerId: spk.id)
                                                }
                                            }
                                            .onExitCommand {
                                                editingSpeakerId = nil
                                                highlightedSuggestionIndex = -1
                                            }
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 3)
                                            .background(
                                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                    .fill(Surface.control(scheme))
                                            )
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                    .strokeBorder(color.opacity(0.7), lineWidth: 0.75)
                                            )
                                        Button("Save") {
                                            commitSpeakerRename(docId: doc.id, speakerId: spk.id)
                                        }
                                        .buttonStyle(ChipButtonStyle(selected: true))
                                        Button {
                                            editingSpeakerId = nil
                                            highlightedSuggestionIndex = -1
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.system(size: 9, weight: .semibold))
                                                .foregroundStyle(.secondary)
                                                .frame(width: 18, height: 18)
                                        }
                                        .buttonStyle(.plain)
                                        .help("Cancel")
                                    }
                                } else {
                                    HStack(spacing: 5) {
                                        Button {
                                            selectedSpeakerFilter = active ? nil : spk.id
                                        } label: {
                                            HStack(spacing: 5) {
                                                Circle().fill(color).frame(width: 6, height: 6)
                                                Text(label)
                                                    .font(.system(size: 11, weight: .semibold))
                                                Text(MeetingFormatting.clock(spk.totalSpeakingSeconds))
                                                    .font(.system(size: 10).monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        .buttonStyle(.plain)

                                        if let profile = matchedProfile {
                                            Button {
                                                openSpeakerProfile(profile, returnToMeetingId: doc.id)
                                            } label: {
                                                Image(systemName: "person.crop.circle")
                                                    .font(.system(size: 10.5))
                                                    .foregroundStyle(.secondary)
                                            }
                                            .buttonStyle(.plain)
                                            .help("Open \(profile.name)’s profile")
                                        }

                                        Button {
                                            editingSpeakerId = spk.id
                                            editingSpeakerName = label
                                            highlightedSuggestionIndex = -1
                                            speakerFieldFocused = true
                                        } label: {
                                            Image(systemName: "pencil")
                                                .font(.system(size: 9.5))
                                                .foregroundStyle(.secondary)
                                                .padding(.leading, 1)
                                        }
                                        .buttonStyle(.plain)
                                        .help("Assign or rename \(label) (saved for future meetings)")
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(
                                        active ? color.opacity(scheme == .dark ? 0.24 : 0.16) : Surface.control(scheme),
                                        in: Capsule()
                                    )
                                    .overlay(
                                        Capsule().strokeBorder(
                                            active ? color.opacity(0.7) : Surface.hairline(scheme),
                                            lineWidth: 0.5
                                        )
                                    )
                                    .contextMenu {
                                        Button("Rename Speaker") {
                                            editingSpeakerId = spk.id
                                            editingSpeakerName = label
                                            highlightedSuggestionIndex = -1
                                            speakerFieldFocused = true
                                        }
                                        if let profile = matchedProfile {
                                            Button("Open Profile for \(profile.name)…") {
                                                openSpeakerProfile(profile, returnToMeetingId: doc.id)
                                            }
                                        } else {
                                            Button("Manage Speaker Profiles…") {
                                                openSpeakerProfilesList(returnToMeetingId: doc.id)
                                            }
                                        }
                                        Divider()
                                        Button(active ? "Show All Speakers" : "Filter to \(label)") {
                                            selectedSpeakerFilter = active ? nil : spk.id
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.bottom, 7)
                    }

                    if let editSpkId = editingSpeakerId {
                        speakerAutocompleteDropdown(
                            docId: doc.id,
                            speakerId: editSpkId,
                            suggestions: suggestions
                        )
                        .padding(.horizontal, 14)
                        .padding(.bottom, 8)
                    }
                }

                // Search bar
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    TextField("Search transcript…", text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Surface.control(scheme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
                )
                .padding(.horizontal, 14)
                .padding(.bottom, 8)

                Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)

                // Full-width scrollable transcript turns
                if filteredSegments.isEmpty {
                    VStack(spacing: 6) {
                        Spacer()
                        Text("No matching turns")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        if !query.isEmpty || selectedSpeakerFilter != nil {
                            Button("Clear filters") {
                                searchQuery = ""
                                selectedSpeakerFilter = nil
                            }
                            .buttonStyle(ChipButtonStyle(selected: false))
                        }
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(filteredSegments) { seg in
                                let spkIdx = doc.speakers.firstIndex(where: { $0.id == seg.speakerId }) ?? 0
                                let isYou = doc.speakers.indices.contains(spkIdx) ? doc.speakers[spkIdx].isYou : false
                                let color = speakerColor(index: spkIdx, isYou: isYou)
                                let hovered = hoveredSegmentId == seg.id
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Circle().fill(color).frame(width: 6, height: 6)
                                        Text(doc.resolvedLabel(for: seg.speakerId))
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .foregroundStyle(color)
                                        Text(MeetingFormatting.clock(seg.start))
                                            .font(.system(size: 10.5).monospacedDigit())
                                            .foregroundStyle(.secondary)
                                        if seg.isOverlap {
                                            statusPill("overlap", color: .orange)
                                        }
                                        Spacer()
                                        if hovered {
                                            Button {
                                                let line = "\(doc.resolvedLabel(for: seg.speakerId)): \(seg.text)"
                                                store.onCopyText?(line)
                                            } label: {
                                                Image(systemName: "doc.on.doc")
                                                    .font(.system(size: 10))
                                                    .foregroundStyle(.secondary)
                                            }
                                            .buttonStyle(.plain)
                                            .help("Copy turn")
                                        }
                                    }
                                    Text(seg.text)
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(.primary)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(hovered ? Surface.wash(scheme) : Color.clear)
                                )
                                .onHover {
                                    hoveredSegmentId = $0 ? seg.id : (hoveredSegmentId == seg.id ? nil : hoveredSegmentId)
                                }
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 10)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)
                notesEditor(
                    text: Binding(
                        get: { store.selectedMeetingNotes },
                        set: { next in
                            store.selectedMeetingNotes = next
                            store.onSaveMeetingNotes?(doc.id, next)
                        }
                    ),
                    placeholder: "Add notes, decisions, or action items for this meeting…"
                )
            }
        }
    }

    // MARK: - Finalizing & Recovery Canvases

    private func finalizingCanvas(_ rec: MeetingSessionRecord) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button {
                    closeMeetingDetail()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left").font(.system(size: 10.5, weight: .semibold))
                        Text("Meetings").font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(QuietButtonStyle())
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            VStack(spacing: 10) {
                ProgressView().controlSize(.regular)
                Text(rec.title)
                    .font(.system(size: 14, weight: .semibold))
                Text(store.meetingStatusMessage ?? "Diarizing speakers and finalizing transcript…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func interruptedCanvas(_ rec: MeetingSessionRecord) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button {
                    closeMeetingDetail()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left").font(.system(size: 10.5, weight: .semibold))
                        Text("Meetings").font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(QuietButtonStyle())
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            VStack(spacing: 10) {
                Image(systemName: "arrow.clockwise.circle")
                    .font(.system(size: 26))
                    .foregroundStyle(.orange)
                Text(rec.title)
                    .font(.system(size: 14, weight: .semibold))
                Text("This \(MeetingFormatting.clock(rec.durationSeconds)) meeting audio is safely saved on disk and ready to finalize.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 310)
                Button("Recover & Transcribe Now") {
                    store.onRefinalizeMeeting?(rec.id)
                }
                .buttonStyle(MatteButtonStyle(prominent: true))
                .disabled(store.isFinalizingMeeting)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Shared Subviews & Helpers

    private func notesEditor(text: Binding<String>, placeholder: String) -> some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: text)
                .font(.system(size: 12.5))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if text.wrappedValue.isEmpty {
                Text(placeholder)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 10)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var liveLevelMeters: some View {
        TimelineView(.animation(minimumInterval: 0.1)) { _ in
            HStack(spacing: 8) {
                meterPill(label: "Mic", value: store.meetingMicLevelProvider?() ?? 0)
                if store.config.meetingCaptureMode == .dualChannel {
                    meterPill(label: "Call", value: store.meetingSystemLevelProvider?() ?? 0)
                }
            }
        }
    }

    private func meterPill(label: String, value: Float) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.1))
                    Capsule().fill(Palette.accent)
                        .frame(width: max(3, geo.size.width * CGFloat(min(1, max(0, value)))))
                }
            }
            .frame(width: 28, height: 4.5)
        }
    }

    private var meetingSetupBanner: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return HStack(spacing: 8) {
            if store.isSettingUpMeetingModels {
                ProgressView().controlSize(.small)
                Text(store.meetingSetupMessage ?? "Setting up meeting diarization models…")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
            } else {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Palette.accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Set up speaker diarization")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(store.meetingSetupMessage ?? "Pre-download models now so meetings finalize fast after Stop.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(store.meetingSetupMessage == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Button("Set Up") {
                    store.onSetupMeetingModels?()
                }
                .buttonStyle(ChipButtonStyle(selected: true))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(shape.fill(Surface.control(scheme)))
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
    }

    private var permissionWarningBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(.orange)
            Text("Call audio is silent. Grant “System Audio Recording Only” for Yap.")
                .font(.system(size: 11))
                .lineLimit(1)
            Spacer()
            Button("Open Settings") {
                store.onOpenSystemSettings?("Privacy_AudioCapture")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.12))
    }

    // MARK: - Speaker Autocomplete Dropdown & Profiles Workspace

    private func speakerAutocompleteDropdown(
        docId: String,
        speakerId: String,
        suggestions: [SpeakerVoiceprintStore.Entry]
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let typed = editingSpeakerName.trimmingCharacters(in: .whitespacesAndNewlines)
        let exactMatch = store.speakerProfiles.contains {
            $0.name.caseInsensitiveCompare(typed) == .orderedSame
        }
        let lowerTyped = typed.lowercased()
        let isGenericTyped = lowerTyped.isEmpty || lowerTyped.hasPrefix("speaker ") || lowerTyped == "remote" || lowerTyped == "you"

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("SAVED SPEAKERS")
                    .font(.system(size: 9.5, weight: .semibold))
                    .tracking(0.5)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    openSpeakerProfilesList(returnToMeetingId: docId)
                } label: {
                    HStack(spacing: 3) {
                        Text("Manage Profiles")
                            .font(.system(size: 10.5, weight: .medium))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                    }
                    .foregroundStyle(Palette.accent)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.top, 7)
            .padding(.bottom, 5)

            if suggestions.isEmpty {
                Text(store.speakerProfiles.isEmpty
                    ? "Type a name and press Return — Yap saves their voiceprint for future meetings."
                    : "No saved speakers match “\(typed)”.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 7)
            } else {
                VStack(spacing: 2) {
                    ForEach(Array(suggestions.enumerated()), id: \.element.id) { idx, entry in
                        let selected = idx == highlightedSuggestionIndex
                        HStack(spacing: 8) {
                            Button {
                                commitSpeakerRename(docId: docId, speakerId: speakerId, overrideName: entry.name)
                            } label: {
                                HStack(spacing: 8) {
                                    speakerAvatarBadge(name: entry.name, size: 20)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(entry.name)
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        if let role = entry.role, !role.isEmpty {
                                            Text(role)
                                                .font(.system(size: 10))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 4)
                                    if entry.hasVoiceprint {
                                        statusPill(
                                            entry.sampleCount == 1 ? "1 sample" : "\(entry.sampleCount) samples",
                                            color: .green
                                        )
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                openSpeakerProfile(entry, returnToMeetingId: docId)
                            } label: {
                                Image(systemName: "person.crop.circle")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 22, height: 22)
                            }
                            .buttonStyle(.plain)
                            .help("Edit \(entry.name)’s profile")
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4.5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(selected ? Palette.accent.opacity(scheme == .dark ? 0.22 : 0.14) : Color.clear)
                        )
                    }
                }
                .padding(.horizontal, 4)
                .padding(.bottom, 5)
            }

            if !isGenericTyped && !exactMatch {
                Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)
                Button {
                    commitSpeakerRename(docId: docId, speakerId: speakerId, overrideName: typed)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Palette.accent)
                        Text("Assign & save “\(typed)”")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.primary)
                        Spacer()
                        Text("Return")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .background(shape.fill(Surface.card(scheme)))
        .clipShape(shape)
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
        .shadow(color: .black.opacity(scheme == .dark ? 0.26 : 0.08), radius: 8, y: 3)
    }

    private var speakerProfilesListCanvas: some View {
        let query = profileSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = store.speakerProfiles.filter { entry in
            guard !query.isEmpty else { return true }
            return entry.name.lowercased().contains(query)
                || (entry.role?.lowercased().contains(query) == true)
                || (entry.notes?.lowercased().contains(query) == true)
        }

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    closeSpeakerProfiles()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(profileReturnMeetingId != nil ? "Back to Meeting" : "Meetings")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(QuietButtonStyle())

                Spacer()

                Button {
                    openNewSpeakerProfile()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Add Speaker")
                    }
                }
                .buttonStyle(MatteButtonStyle())
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 6)

            VStack(alignment: .leading, spacing: 2) {
                Text("Speaker Profiles")
                    .font(.system(size: 14.5, weight: .semibold))
                Text("Saved speakers autocomplete when naming and match voices automatically in future meetings.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 9)

            // Search bar
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField("Search speakers…", text: $profileSearchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                if !profileSearchQuery.isEmpty {
                    Button {
                        profileSearchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Surface.control(scheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
            )
            .padding(.horizontal, 14)
            .padding(.bottom, 8)

            Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)

            if filtered.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "person.2.wave.2")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(.secondary.opacity(0.55))
                    Text(store.speakerProfiles.isEmpty ? "No saved speakers yet" : "No matching speakers")
                        .font(.system(size: 13, weight: .semibold))
                    Text(store.speakerProfiles.isEmpty
                        ? "Rename any speaker in a meeting transcript or click Add Speaker above to create a profile."
                        : "Try a different search term.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 300)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(filtered) { entry in
                            let hovered = hoveredProfileId == entry.id
                            let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
                            let mCount = store.speakerMeetingCounts[entry.name.lowercased()] ?? 0
                            HStack(spacing: 10) {
                                speakerAvatarBadge(name: entry.name, size: 28)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(entry.name)
                                            .font(.system(size: 12.5, weight: .semibold))
                                            .lineLimit(1)
                                        if entry.hasVoiceprint {
                                            statusPill(
                                                entry.sampleCount == 1 ? "Voiceprint" : "Voiceprint · \(entry.sampleCount)",
                                                color: .green
                                            )
                                        }
                                    }
                                    HStack(spacing: 5) {
                                        if let role = entry.role, !role.isEmpty {
                                            Text(role)
                                                .lineLimit(1)
                                            Text("·")
                                        }
                                        Text(mCount == 1 ? "1 meeting" : "\(mCount) meetings")
                                            .monospacedDigit()
                                    }
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                }

                                Spacer(minLength: 4)

                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                                    .opacity(hovered ? 1 : 0.45)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(shape.fill(hovered ? Surface.wash(scheme) : Color.clear))
                            .overlay(shape.strokeBorder(hovered ? Surface.faintHairline(scheme) : Color.clear, lineWidth: 0.5))
                            .contentShape(shape)
                            .onHover { hoveredProfileId = $0 ? entry.id : (hoveredProfileId == entry.id ? nil : hoveredProfileId) }
                            .onTapGesture {
                                openSpeakerProfile(entry, returnToMeetingId: profileReturnMeetingId)
                            }
                            .contextMenu {
                                Button("Edit Profile") {
                                    openSpeakerProfile(entry, returnToMeetingId: profileReturnMeetingId)
                                }
                                if entry.hasVoiceprint {
                                    Button("Reset Voiceprint") {
                                        store.onClearSpeakerVoiceprint?(entry.name)
                                    }
                                }
                                Divider()
                                Button("Delete Profile…", role: .destructive) {
                                    pendingDeleteProfileName = entry.name
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var speakerProfileEditorCanvas: some View {
        let existing = selectedProfileName.flatMap { name in
            store.speakerProfiles.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        }
        let trimmedDraft = profileDraftName.trimmingCharacters(in: .whitespacesAndNewlines)
        let isDirty: Bool = {
            if isCreatingNewProfile { return !trimmedDraft.isEmpty }
            guard let existing else { return !trimmedDraft.isEmpty }
            return trimmedDraft != existing.name
                || profileDraftRole.trimmingCharacters(in: .whitespacesAndNewlines) != (existing.role ?? "")
                || profileDraftNotes.trimmingCharacters(in: .whitespacesAndNewlines) != (existing.notes ?? "")
        }()

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    selectedProfileName = nil
                    isCreatingNewProfile = false
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("Speakers")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(QuietButtonStyle())

                Spacer()

                if let existing {
                    Button {
                        pendingDeleteProfileName = existing.name
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 26)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(Surface.control(scheme))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("Delete profile")
                }

                Button(isCreatingNewProfile ? "Add Speaker" : "Save Changes") {
                    saveCurrentSpeakerProfile()
                }
                .buttonStyle(MatteButtonStyle(prominent: true))
                .disabled(trimmedDraft.isEmpty || !isDirty)
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 8)

            Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Header avatar + name
                    HStack(spacing: 10) {
                        speakerAvatarBadge(name: trimmedDraft.isEmpty ? "?" : trimmedDraft, size: 36)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(isCreatingNewProfile ? "New Speaker Profile" : (existing?.name ?? trimmedDraft))
                                .font(.system(size: 14.5, weight: .semibold))
                            if let existing {
                                Text(existing.hasVoiceprint
                                    ? "Voiceprint active · enrolled from \(existing.sampleCount) \(existing.sampleCount == 1 ? "meeting sample" : "meeting samples")"
                                    : "No voiceprint enrolled yet")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    // Editable fields
                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Name")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            TextField("Full name", text: $profileDraftName)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(Surface.control(scheme))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
                                )
                            if !isCreatingNewProfile {
                                Text("Renaming updates this speaker across saved meeting transcripts.")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.tertiary)
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Role / Company (optional)")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            TextField("e.g. Product Designer · Acme", text: $profileDraftRole)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(Surface.control(scheme))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
                                )
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Notes (optional)")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            TextEditor(text: $profileDraftNotes)
                                .font(.system(size: 12))
                                .scrollContentBackground(.hidden)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 5)
                                .frame(height: 68)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(Surface.control(scheme))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
                                )
                        }
                    }

                    // Voiceprint management card
                    if let existing {
                        let cardShape = RoundedRectangle(cornerRadius: 9, style: .continuous)
                        HStack(spacing: 10) {
                            Image(systemName: existing.hasVoiceprint ? "waveform.badge.checkmark" : "waveform")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(existing.hasVoiceprint ? .green : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(existing.hasVoiceprint ? "Voiceprint Enrolled" : "No Voiceprint Yet")
                                    .font(.system(size: 12, weight: .semibold))
                                Text(existing.hasVoiceprint
                                    ? "Used to automatically label \(existing.name) in future meetings."
                                    : "Assign \(existing.name) to a speaker in any finalized meeting to learn their voice.")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            if existing.hasVoiceprint {
                                Button("Reset") {
                                    store.onClearSpeakerVoiceprint?(existing.name)
                                }
                                .buttonStyle(ChipButtonStyle(selected: false))
                                .help("Clear saved voice embedding while keeping profile details")
                            }
                        }
                        .padding(10)
                        .background(cardShape.fill(Surface.control(scheme)))
                        .overlay(cardShape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
                    }

                    // Meetings featuring this speaker
                    if !isCreatingNewProfile && !profileMeetings.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("MEETINGS (\(profileMeetings.count))")
                                .font(.system(size: 10, weight: .semibold))
                                .tracking(0.5)
                                .foregroundStyle(.secondary)
                            ForEach(profileMeetings) { session in
                                Button {
                                    showingSpeakerProfiles = false
                                    selectedProfileName = nil
                                    isCreatingNewProfile = false
                                    profileReturnMeetingId = nil
                                    openMeeting(session.id)
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: session.captureMode == .dualChannel ? "person.2.wave.2" : "mic")
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                        VStack(alignment: .leading, spacing: 1.5) {
                                            Text(session.title)
                                                .font(.system(size: 12, weight: .semibold))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text("\(MeetingFormatting.clock(session.durationSeconds)) · \(session.wordCount) words")
                                                .font(.system(size: 10.5).monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 7)
                                    .background(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill(Surface.control(scheme))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(14)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func speakerAvatarBadge(name: String, size: CGFloat) -> some View {
        let parts = name.split(whereSeparator: \.isWhitespace)
        let initials: String = {
            if parts.count >= 2 {
                return "\(parts[0].prefix(1))\(parts[1].prefix(1))".uppercased()
            }
            return String(name.prefix(2)).uppercased()
        }()
        let hash = abs(name.lowercased().utf8.reduce(0) { ($0 &* 31) &+ Int($1) })
        let color = speakerPalette[hash % speakerPalette.count]
        return ZStack {
            Circle().fill(color.opacity(scheme == .dark ? 0.28 : 0.18))
            Text(initials.isEmpty ? "?" : initials)
                .font(.system(size: size * 0.40, weight: .bold))
                .foregroundStyle(color)
        }
        .frame(width: size, height: size)
    }

    private func openSpeakerProfilesList(returnToMeetingId: String?) {
        editingSpeakerId = nil
        highlightedSuggestionIndex = -1
        profileReturnMeetingId = returnToMeetingId
        selectedProfileName = nil
        isCreatingNewProfile = false
        profileSearchQuery = ""
        showingSpeakerProfiles = true
        store.reloadMeetings()
    }

    private func openSpeakerProfile(_ entry: SpeakerVoiceprintStore.Entry, returnToMeetingId: String?) {
        editingSpeakerId = nil
        highlightedSuggestionIndex = -1
        profileReturnMeetingId = returnToMeetingId
        selectedProfileName = entry.name
        isCreatingNewProfile = false
        profileDraftName = entry.name
        profileDraftRole = entry.role ?? ""
        profileDraftNotes = entry.notes ?? ""
        profileMeetings = []
        showingSpeakerProfiles = true
        store.meetingsForSpeaker(named: entry.name) { records in
            if self.selectedProfileName?.caseInsensitiveCompare(entry.name) == .orderedSame {
                self.profileMeetings = records
            }
        }
    }

    private func openNewSpeakerProfile() {
        selectedProfileName = nil
        isCreatingNewProfile = true
        profileDraftName = ""
        profileDraftRole = ""
        profileDraftNotes = ""
        profileMeetings = []
    }

    private func closeSpeakerProfiles() {
        showingSpeakerProfiles = false
        selectedProfileName = nil
        isCreatingNewProfile = false
        if let returnId = profileReturnMeetingId {
            profileReturnMeetingId = nil
            store.selectMeeting(id: returnId)
        }
    }

    private func saveCurrentSpeakerProfile() {
        let newName = profileDraftName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty else { return }
        let oldName = isCreatingNewProfile ? nil : selectedProfileName
        store.onSaveSpeakerProfile?(oldName, newName, profileDraftRole, profileDraftNotes)
        selectedProfileName = newName
        isCreatingNewProfile = false
        store.meetingsForSpeaker(named: newName) { records in
            self.profileMeetings = records
        }
    }

    private func statusPill(_ title: String, color: Color) -> some View {
        Text(title)
            .font(.system(size: 9.5, weight: .semibold))
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    private func languageLabel(_ mode: MeetingLanguageMode) -> String {
        switch mode {
        case .auto: return "Auto"
        case .english: return "English"
        case .multilingual: return "Hinglish"
        }
    }

    private func languageMenuItem(_ title: String, selected: Bool) -> some View {
        HStack {
            Text(title)
            if selected {
                Image(systemName: "checkmark")
            }
        }
    }

    private func speakerColor(index: Int, isYou: Bool) -> Color {
        if isYou { return Palette.accent }
        return speakerPalette[(index + 1) % speakerPalette.count]
    }

    private func startMeeting() {
        let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        store.onStartMeeting?(title.isEmpty ? nil : title)
        newTitle = ""
        livePane = .transcript
    }

    private func openMeeting(_ id: String) {
        selectedSpeakerFilter = nil
        searchQuery = ""
        editingSpeakerId = nil
        editingTitle = false
        detailPane = .transcript
        store.selectMeeting(id: id)
    }

    private func closeMeetingDetail() {
        selectedSpeakerFilter = nil
        searchQuery = ""
        editingSpeakerId = nil
        editingTitle = false
        store.selectMeeting(id: nil)
    }

    private func commitSpeakerRename(docId: String, speakerId: String, overrideName: String? = nil) {
        let raw = overrideName ?? editingSpeakerName
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        editingSpeakerId = nil
        highlightedSuggestionIndex = -1
        guard !name.isEmpty else { return }
        store.onRenameMeetingSpeaker?(docId, speakerId, name)
    }

    private func commitTitleRename(docId: String) {
        let title = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        editingTitle = false
        guard !title.isEmpty else { return }
        store.onRenameMeetingTitle?(docId, title)
    }

    private func combinedMarkdown(for doc: MeetingTranscriptDocument, notes: String) -> String {
        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedNotes.isEmpty else { return doc.renderMarkdown() }
        return "# \(doc.title)\n\n## Notes\n\n\(trimmedNotes)\n\n## Transcript\n\n"
            + doc.segments.map { "**[\(MeetingFormatting.clock($0.start))] \(doc.resolvedLabel(for: $0.speakerId))**: \($0.text)" }.joined(separator: "\n\n")
            + "\n"
    }
}
