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
    @FocusState private var speakerFieldFocused: Bool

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

            if store.isRecordingMeeting && (store.selectedMeetingId == nil || store.selectedMeetingId == store.activeMeetingId) {
                liveRecordingCanvas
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

                Button("Copy MD") {
                    store.onCopyText?(combinedMarkdown(for: doc, notes: store.selectedMeetingNotes))
                }
                .buttonStyle(MatteButtonStyle())

                Menu {
                    Button("Copy Transcript Only") {
                        store.onCopyText?(doc.renderMarkdown())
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
                // Speaker chips (filter + clean inline rename with auto-focus & Esc cancel)
                if !doc.speakers.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(doc.speakers.enumerated()), id: \.element.id) { idx, spk in
                                let color = speakerColor(index: idx, isYou: spk.isYou)
                                let active = selectedSpeakerFilter == spk.id
                                if editingSpeakerId == spk.id {
                                    HStack(spacing: 4) {
                                        TextField("Speaker name", text: $editingSpeakerName)
                                            .textFieldStyle(.plain)
                                            .font(.system(size: 11))
                                            .frame(width: 92)
                                            .focused($speakerFieldFocused)
                                            .onSubmit { commitSpeakerRename(docId: doc.id, speakerId: spk.id) }
                                            .onExitCommand { editingSpeakerId = nil }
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
                                    }
                                } else {
                                    HStack(spacing: 5) {
                                        Button {
                                            selectedSpeakerFilter = active ? nil : spk.id
                                        } label: {
                                            HStack(spacing: 5) {
                                                Circle().fill(color).frame(width: 6, height: 6)
                                                Text(doc.resolvedLabel(for: spk.id))
                                                    .font(.system(size: 11, weight: .semibold))
                                                Text(MeetingFormatting.clock(spk.totalSpeakingSeconds))
                                                    .font(.system(size: 10).monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        .buttonStyle(.plain)

                                        Button {
                                            editingSpeakerId = spk.id
                                            editingSpeakerName = doc.resolvedLabel(for: spk.id)
                                            speakerFieldFocused = true
                                        } label: {
                                            Image(systemName: "pencil")
                                                .font(.system(size: 9.5))
                                                .foregroundStyle(.secondary)
                                                .padding(.leading, 2)
                                        }
                                        .buttonStyle(.plain)
                                        .help("Rename \(doc.resolvedLabel(for: spk.id)) (saved for future meetings)")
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
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.bottom, 7)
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

    private func commitSpeakerRename(docId: String, speakerId: String) {
        let name = editingSpeakerName.trimmingCharacters(in: .whitespacesAndNewlines)
        editingSpeakerId = nil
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
