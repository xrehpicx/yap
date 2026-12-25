import AppKit
import SwiftUI

/// Side-by-side Notes scratchpad rendered in HomeView's right pane while a meeting is live,
/// finalizing, or open for review — so you can read the transcript and write/dictate notes together.
struct MeetingSideNotesPane: View {
    @ObservedObject var store: AppStore
    var onCollapse: (() -> Void)? = nil
    /// False inside `MeetingCompanionRail` when its Agent/Notes header replaces this one.
    var showsHeader = true
    /// False when an enclosing rail already draws the card.
    var drawsCard = true
    var headerHeight: CGFloat = 32
    @Environment(\.colorScheme) private var scheme
    @State private var momentsCollapsed = false
    @FocusState private var editorFocused: Bool

    /// Moments shown in review: `moments.json` plus `- [14:22]` lines typed straight into notes.
    private var reviewMoments: [MeetingMoment] {
        guard !isLive else { return [] }
        return MeetingStore.reviewMoments(moments: store.selectedMeetingMoments, notes: store.selectedMeetingNotes)
    }

    private var isLive: Bool {
        store.isRecordingMeeting && store.viewingLiveMeeting
    }

    private var notesBinding: Binding<String> {
        if isLive {
            return Binding(
                get: { store.activeMeetingNotes },
                set: { next in
                    store.activeMeetingNotes = next
                    if let id = store.activeMeetingId {
                        store.onSaveMeetingNotes?(id, next)
                    }
                }
            )
        }
        return Binding(
            get: { store.selectedMeetingNotes },
            set: { next in
                store.selectedMeetingNotes = next
                if let id = store.selectedMeetingId {
                    store.onSaveMeetingNotes?(id, next)
                }
            }
        )
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            if showsHeader {
                HStack(spacing: 6) {
                    Image(systemName: "note.text")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text("Notes")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer()
                    if let onCollapse {
                        Button(action: onCollapse) {
                            Image(systemName: "sidebar.right")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(QuietButtonStyle())
                        .help("Hide Notes")
                        .accessibilityLabel("Hide Notes")
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: headerHeight)

                Rectangle()
                    .fill(Surface.faintHairline(scheme))
                    .frame(height: 0.5)
            }

            let moments = reviewMoments
            if !moments.isEmpty, let meetingId = store.selectedMeetingId {
                Button {
                    withAnimation(.easeOut(duration: 0.18)) { momentsCollapsed.toggle() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                            .rotationEffect(.degrees(momentsCollapsed ? 0 : 90))
                        Text("Moments")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("\(moments.count)")
                            .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.tertiary)
                        Spacer()
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .frame(height: 26)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(momentsCollapsed ? "Show moments" : "Hide moments")

                if !momentsCollapsed {
                    ScrollView {
                        MeetingMomentsList(store: store, meetingId: meetingId, moments: moments)
                    }
                    .frame(maxHeight: 230)
                    .fixedSize(horizontal: false, vertical: true)
                }

                Rectangle()
                    .fill(Surface.faintHairline(scheme))
                    .frame(height: 0.5)
            }

            ZStack(alignment: .topLeading) {
                TextEditor(text: notesBinding)
                    .font(.system(size: 12.5))
                    .scrollContentBackground(.hidden)
                    .focused($editorFocused)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if notesBinding.wrappedValue.isEmpty {
                    Text(isLive ? "Hold \(store.hotkeyDisplay) to dictate" : "Add notes")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 10)
                    .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear {
                if !isLive && store.meetingNotesPaneOverride == true && notesBinding.wrappedValue.isEmpty {
                    DispatchQueue.main.async { editorFocused = true }
                }
            }
        }
        .background(shape.fill(drawsCard ? Surface.card(scheme) : Color.clear))
        .clipShape(shape)
        .overlay(shape.strokeBorder(drawsCard ? Surface.hairline(scheme) : Color.clear, lineWidth: 0.5))
    }
}

/// Compact Record composer card for Home Option B's right rail (`Meeting title (optional)` + orange `● Record`,
/// plus `Auto / Online Call / Room Mic` chips & language selector). Also shows the active recording return
/// banner if a meeting is currently recording while the user browses Home.
struct HomeRecordComposerCard: View {
    @ObservedObject var store: AppStore
    let railWidth: CGFloat
    private var compact: Bool { railWidth < 288 }
    @Environment(\.colorScheme) private var scheme
    @State private var newTitle = ""

    var body: some View {
        if store.isRecordingMeeting {
            Button {
                store.selectMeeting(id: nil)
                store.viewingLiveMeeting = true
            } label: {
                let bannerShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
                let tint: Color = store.isMeetingPaused ? .orange : .red
                HStack(spacing: 8) {
                    Circle().fill(tint).frame(width: 7, height: 7)
                    Text("\(store.isMeetingPaused ? "Paused" : "Recording") \(MeetingFormatting.clock(store.meetingElapsedSeconds))")
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text("Return")
                        .onOneLine()
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Palette.accent)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Palette.accent)
                        .offset(y: -0.5)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 9)
                .background(bannerShape.fill(tint.opacity(scheme == .dark ? 0.16 : 0.09)))
                .overlay(bannerShape.strokeBorder(tint.opacity(0.32), lineWidth: 0.6))
            }
            .buttonStyle(.plain)
        } else {
            let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
            VStack(spacing: 0) {
                HStack(spacing: 7) {
                    Image(systemName: "note.text")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)

                    TextField(compact ? "Meeting title" : "Meeting title (optional)", text: $newTitle)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .onSubmit { startMeeting() }

                    Button {
                        startMeeting()
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(Palette.ink(.light))
                                .frame(width: 5.5, height: 5.5)
                            Text("Record")
                        }
                    }
                    .buttonStyle(MatteButtonStyle(prominent: true))
                    .help(
                        store.meetingHotkeyDisplay.map { "Start recording a meeting (\($0))" }
                            ?? "Start recording a meeting (set a shortcut in Settings → Shortcuts)"
                    )
                }
                .padding(.leading, 11)
                .padding(.trailing, 10)
                .padding(.vertical, 9)

                Rectangle()
                    .fill(Surface.faintHairline(scheme))
                    .frame(height: 0.5)

                HStack(spacing: 4) {
                    Button("Auto") {
                        store.updateConfig { $0.meetingCaptureAuto = true }
                    }
                    .buttonStyle(ChipButtonStyle(selected: store.config.meetingCaptureAuto))
                    .lineLimit(1)
                    .fixedSize()
                    .help("Captures call audio when in a meeting, or uses your room mic for in-person talks (ignores music apps)")

                    Button(compact ? "Call" : "Online Call") {
                        store.updateConfig {
                            $0.meetingCaptureAuto = false
                            $0.meetingCaptureMode = .dualChannel
                        }
                    }
                    .buttonStyle(ChipButtonStyle(selected: !store.config.meetingCaptureAuto && store.config.meetingCaptureMode == .dualChannel))
                    .lineLimit(1)
                    .fixedSize()
                    .help("Always captures both your microphone ('You') and all system audio")

                    Button(compact ? "Room" : "Room Mic") {
                        store.updateConfig {
                            $0.meetingCaptureAuto = false
                            $0.meetingCaptureMode = .singleMic
                        }
                    }
                    .buttonStyle(ChipButtonStyle(selected: !store.config.meetingCaptureAuto && store.config.meetingCaptureMode == .singleMic))
                    .lineLimit(1)
                    .fixedSize()
                    .help("Captures a single shared microphone for in-person meetings")

                    Spacer(minLength: 2)

                    Menu {
                        Button {
                            store.updateConfig { $0.meetingLanguage = .auto }
                        } label: {
                            languageItem("Auto", selected: store.config.meetingLanguage == .auto)
                        }
                        Button {
                            store.updateConfig { $0.meetingLanguage = .english }
                        } label: {
                            languageItem("English", selected: store.config.meetingLanguage == .english)
                        }
                        Button {
                            store.updateConfig { $0.meetingLanguage = .multilingual }
                        } label: {
                            languageItem("Hinglish / Multi", selected: store.config.meetingLanguage == .multilingual)
                        }
                    } label: {
                        HStack(spacing: 2.5) {
                            Image(systemName: "globe")
                                .font(.system(size: 9))
                            Text(shortLanguageLabel(store.config.meetingLanguage))
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.visible)
                    .tint(.secondary)
                    .fixedSize()
                    .padding(.horizontal, 5)
                    .frame(height: 21)
                    .background(
                        RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                            .fill(Surface.control(scheme))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                            .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
                    )
                    .help("English uses fast Core ML. Hinglish / Multi uses Qwen3-ASR for code-switched speech.")
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 7)
            }
            .background(shape.fill(Surface.card(scheme)))
            .clipShape(shape)
            .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
            .shadow(color: .black.opacity(scheme == .dark ? 0.22 : 0.06), radius: 6, y: 2)
        }
    }

    private func startMeeting() {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        store.selectMeeting(id: nil)
        store.showingSpeakerProfiles = false
        store.viewingLiveMeeting = true
        store.onStartMeeting?(trimmed)
        newTitle = ""
    }

    private func shortLanguageLabel(_ lang: MeetingLanguageMode) -> String {
        switch lang {
        case .auto: return "Auto"
        case .english: return "EN"
        case .multilingual: return "Multi"
        }
    }

    @ViewBuilder
    private func languageItem(_ title: String, selected: Bool) -> some View {
        if selected {
            Label(title, systemImage: "checkmark")
        } else {
            Text(title)
        }
    }
}

/// Compact single-row Ambient status bar directly beneath Record in Home Option B's right rail:
/// `● Ambient · <N> moments    Timeline >   Mute`.
struct HomeCompactAmbientBar: View {
    @ObservedObject var store: AppStore
    @Environment(\.colorScheme) private var scheme

    private var todaysAmbientMomentsCount: Int { store.homeLibrary.todayCount }

    private var isVisible: Bool {
        store.ambientSnapshot.isRunningOrFinalizing || todaysAmbientMomentsCount > 0
    }

    static func subtitle(_ snapshot: AmbientRecordingController.Snapshot, count: Int) -> String {
        if case .finalizing(let n) = snapshot.phase { return "\(n) left" }
        if snapshot.isPrivacyMuted { return "Muted" }
        switch snapshot.phase {
        case .pausedForManualMeeting, .pausedClamshell, .pausedGhostNearby: return "Paused"
        case .sleeping: return "Sleeping"
        case .privacyMuted: return "Muted"
        default: break
        }
        if count > 0 { return "\(count) moment\(count == 1 ? "" : "s")" }
        return snapshot.isActivelyListening ? "Listening" : "Off"
    }

    var body: some View {
        if isVisible {
            let snap = store.ambientSnapshot
            let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
            let count = todaysAmbientMomentsCount
            let isMuted = snap.isPrivacyMuted
            let isFinalizingOff: Bool = {
                if case .finalizing = snap.phase { return true }
                return false
            }()
            let isCapturing = snap.isEnabled && !isMuted && snap.isCapturing
            let recordingRed = Color(red: 0.92, green: 0.27, blue: 0.23)
            let dotColor: Color = {
                if !snap.isActivelyListening { return Color.secondary.opacity(0.45) }
                return isCapturing ? recordingRed : Color(red: 0.19, green: 0.82, blue: 0.35)
            }()
            let subtitleText = Self.subtitle(snap, count: count)

            HStack(spacing: 6) {
                Button {
                    store.selectedTab = .ambient
                } label: {
                    // Beside a narrow column the arrow is enough; the status is what must be read.
                    ViewThatFits(in: .horizontal) {
                        ForEach([true, false], id: \.self) { titled in
                            HStack(spacing: 6) {
                                if isFinalizingOff {
                                    ProgressView().controlSize(.mini).frame(width: 9, height: 9)
                                } else {
                                    Circle()
                                        .fill(dotColor)
                                        .frame(width: 5.5, height: 5.5)
                                }
                                Text("Ambient")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .onOneLine()
                                Text(subtitleText)
                                    .font(.system(size: 10.5).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .onOneLine()
                                Spacer(minLength: 4)
                                HStack(spacing: 3) {
                                    if titled { Text("Timeline").onOneLine() }
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 8.5, weight: .semibold))
                                        .offset(y: -0.5)
                                }
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(Palette.accent)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open the Ambient Timeline")

                if snap.isEnabled {
                    Button(isMuted ? "Resume" : "Mute") {
                        store.onSetAmbientPrivacyMute?(!isMuted, nil)
                    }
                    .buttonStyle(ChipButtonStyle(selected: isMuted))
                    .help(isMuted ? "Resume ambient listening" : "Privacy mute — stops microphone immediately")
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, 5)
            .frame(height: 30)
            .background(shape.fill(Surface.card(scheme)))
            .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
        }
    }
}

/// Native SwiftUI Meeting Notetaker workspace rendered directly inside Yap's Home left canvas.
struct HomeNotetakerView: View {
    @ObservedObject var store: AppStore
    var sideBySideNotesActive: Bool = false
    /// Non-nil when the meeting workspace owns the entire window and aligns its top header
    /// directly alongside the macOS traffic lights.
    var windowChrome: WindowChrome? = nil
    /// True in Home Option B when Record & Ambient live in the right rail and this column is dedicated to Meetings.
    var embeddedInRightRail: Bool = false
    /// When true, this instance stays locked to `libraryCanvas` inside `IsolatedHomeLibraryContainer`
    /// so opening a meeting or speaker profile never tears down the library list or duplicates detail state.
    var libraryOnly: Bool = false
    var isActiveTab: Bool = true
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
    @State private var librarySearchQuery = ""
    @State private var librarySearchOpen = false
    @FocusState private var librarySearchFocused: Bool
    @State private var livePane: LivePane = .notes
    @State private var detailPane: DetailPane = .transcript
    @State private var dismissedAudioWarningSessionId: String? = nil

    @State private var searchQuery = ""
    @FocusState private var transcriptSearchFocused: Bool
    @State private var selectedSpeakerFilter: String? = nil

    private struct TranscriptSpeakerMeta {
        let index: Int
        let isYou: Bool
        let label: String
        let isUnnamed: Bool
        let color: Color
        let profile: SpeakerVoiceprintStore.Entry?
        /// Set while this speaker's name is an unconfirmed voiceprint guess (`Mayank ?`).
        var unsure: AmbientSpeakerInfo? = nil
    }

    private struct TranscriptLayoutCache {
        var key: String = ""
        var moodReadout: String = ""
        var filteredSegments: [MeetingSegment] = []
        var displayBlocks: [TranscriptDisplayBlock] = []
        var blockIdForSegment: [String: String] = [:]
        /// O(log N) active-turn lookup over `filteredSegments` for 30 Hz playback highlighting.
        var timelineIndex = MeetingTimelineIndex([])
    }
    @State private var transcriptCache = TranscriptLayoutCache()

    @State private var editingSpeakerId: String? = nil
    @State private var editingSpeakerName = ""
    @State private var highlightedSuggestionIndex: Int = -1
    @FocusState private var speakerFieldFocused: Bool

    @State private var selectedProfileName: String? = nil
    @State private var profileReturnMeetingId: String? = nil
    @State private var isCreatingNewProfile = false
    @State private var profileSearchQuery = ""
    @State private var profileDraftName = ""
    @State private var profileDraftRole = ""
    @State private var profileDraftNotes = ""
    @State private var profileDraftColorHex: String? = nil
    @State private var profileMeetings: [MeetingSessionRecord] = []
    @State private var hoveredProfileId: String? = nil
    @State private var pendingDeleteProfileName: String? = nil
    @State private var pendingSelfAssignment: SpeakerVoiceprintStore.SelfAssignment?
    @State private var assignmentNotice: String?
    @State private var pendingResetVoiceprint: SpeakerVoiceprintStore.Entry? = nil
    @State private var confirmUnsavedProfileExit = false
    @State private var profileSavedFlash = false
    @State private var showAddSampleFromMeeting = false
    @State private var sampleCandidates: [MeetingStore.MeetingSpeakerEmbeddingCandidate] = []
    @State private var renameCandidateInMeeting = true
    @State private var showVoiceprintSync = false
    @FocusState private var profileNameFocused: Bool

    @State private var editingTitle = false
    @State private var editingLiveTitle = false
    @State private var draftTitle = ""
    @FocusState private var titleFieldFocused: Bool

    @State private var copiedMeetingFeedback = false
    @State private var pendingDeleteSession: MeetingSessionRecord? = nil
    @State private var pendingRetranscribeId: String? = nil
    @State private var showHostLeaveOrEndDialog = false
    @State private var isCombiningMeetings = false
    @State private var selectedCombineIds: Set<String> = []
    @State private var combineTitle = ""
    @State private var combineTrashOriginals = false
    @State private var isRunningCombine = false
    @State private var combineErrorMessage: String? = nil
    @State private var hoveredMeetingId: String? = nil
    /// Transcript turn highlighted after clicking a moment's `[14:22]`, a timeline scrub, or a search step.
    @State private var momentHighlightSegmentId: String? = nil
    /// Bumped on every highlight so only the latest one fades the highlight out.
    @State private var highlightNonce: Int = 0
    /// Search stepping position when there is no playable audio.
    @State private var searchCursorTime: Double = 0
    /// Scroll the transcript to a block (timeline click/scrub, search step), even while paused.
    @State private var transcriptScrollRequest: TranscriptScrollRequest? = nil
    @StateObject private var audioPlayer = MeetingAudioPlayer()
    /// Background-computed SQLite FTS5 + transcript search matches so `body` never does synchronous DB/disk I/O.
    @State private var librarySearchResults: [(session: MeetingSessionRecord, match: MeetingStore.SearchMatch?)] = []
    @State private var librarySearchCompletedQuery: String = ""
    @State private var librarySearchRelated = MeetingRelatedResults()
    /// Adaptive 3-stop palette & cover state scoped strictly to `activeMeetingCoverMeetingId`.
    @State private var activeMeetingCoverMeetingId: String? = nil
    @State private var activeMeetingCoverPalette: CoverColorPalette? = nil
    @State private var activeMeetingCoverImage: NSImage? = nil
    @State private var activeMeetingCoverPath: String? = nil
    @State private var activeMeetingCoverCaption: String = ""
    @State private var activeMeetingCoverRevision = 0
    @State private var generatingCoverMeetingId: String? = nil
    @State private var showMeetingCoverPopover = false
    /// Viewport-aware scroll-to-generate queue + per-meeting cover revisions for `Home → Meetings` rows.
    @StateObject private var listCoverPrefetcher = MeetingListCoverPrefetchQueue()
    /// The hardware look chosen in Settings, for the live-meeting deck and the playback platter.
    @AppStorage(HardwareDeckStyle.storageKey) private var deckStyleRaw = HardwareDeckStyle.default.rawValue
    @AppStorage("yap.hardwareDeck.folded") private var deckFolded = false
    /// Files being dragged over the live meeting.
    @State private var liveDropTargeted = false
    /// A photo opened large from a deck's visuals strip or the platter's rim.
    @State private var deckLightboxPhoto: AmbientSyncedPhoto?

    var body: some View {
        canvasWithMeetingAlerts
            .onChange(of: store.speakerEditorName, initial: true) { _, _ in takeSpeakerEditor() }
            .disabled(store.assigningSelfProfile)
            .overlay {
                if store.assigningSelfProfile {
                    ProgressView("Updating speaker labels…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .alert("Mark “\(pendingSelfAssignment?.source.name ?? "")” as me?",
                   isPresented: Binding(get: { pendingSelfAssignment != nil }, set: { if !$0 { pendingSelfAssignment = nil } }),
                   presenting: pendingSelfAssignment) { plan in
                Button("Cancel", role: .cancel) {}
                Button(plan.owner == nil ? "Mark as me" : "Merge profiles", role: .destructive) {
                    store.markSpeakerAsMe(plan) { owner, notice in
                        assignmentNotice = notice
                        guard let owner else { return }
                        profileSearchQuery = ""
                        if selectedProfileName == plan.source.name {
                            openSpeakerProfile(owner, returnToMeetingId: profileReturnMeetingId)
                        }
                    }
                }
            } message: { plan in
                Text(plan.confirmationMessage)
            }
            .alert("Speaker Profiles", isPresented: Binding(
                get: { assignmentNotice != nil }, set: { if !$0 { assignmentNotice = nil } }
            )) {
                Button("OK") {}
            } message: {
                Text(assignmentNotice ?? "")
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
                Text("“\(profileName)” and all saved voice signatures will be removed. Existing meeting transcripts keep their labels.")
            }
            .alert(
                "Reset all voice signatures?",
                isPresented: Binding(
                    get: { pendingResetVoiceprint != nil },
                    set: { if !$0 { pendingResetVoiceprint = nil } }
                ),
                presenting: pendingResetVoiceprint
            ) { entry in
                Button("Cancel", role: .cancel) { pendingResetVoiceprint = nil }
                Button("Reset All", role: .destructive) {
                    store.onClearSpeakerVoiceprint?(entry.name)
                    pendingResetVoiceprint = nil
                }
            } message: { entry in
                Text("Clears all \(entry.sampleCount) saved voice \(entry.sampleCount == 1 ? "signature" : "signatures") for “\(entry.name)”. Profile name, role, and notes are kept.")
            }
            .alert("Save changes to speaker profile?", isPresented: $confirmUnsavedProfileExit) {
                Button("Save") {
                    saveCurrentSpeakerProfile()
                    exitSpeakerProfileEditor()
                }
                Button("Discard", role: .destructive) {
                    exitSpeakerProfileEditor()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("You have unsaved edits to this speaker’s profile.")
            }
    }

    private var librarySearchTaskKey: String {
        "\(librarySearchQuery)|\(store.meetingsRevision)|\(store.meetingSessions.count)|\(store.activeMeetingId ?? "")|\(store.relatedGate.generation)"
    }

    @MainActor
    private func runLibrarySearch() async {
        librarySearchRelated = MeetingRelatedResults()
        let libQuery = librarySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if libQuery.isEmpty {
            librarySearchResults = []
            librarySearchCompletedQuery = ""
            return
        }
        let savedSessions = store.homeLibrary.sessions
        // Taken with the sessions, before any wait: one that is sealed or deleted after this is
        // neither found by what it means nor taken into that index again.
        let relatedSearch = store.relatedSearch()
        try? await Task.sleep(nanoseconds: 120_000_000)
        guard !Task.isCancelled else { return }
        let computed: [(session: MeetingSessionRecord, match: MeetingStore.SearchMatch?)] = await Task.detached(
            priority: .userInitiated
        ) {
            let ftsIds: Set<String>? = savedSessions.count > 15 && MeetingSearchIndex.shared.index.isComplete
                ? Set(MeetingSearchIndex.shared.search(query: libQuery, limit: 200))
                : nil
            let q = libQuery.lowercased()
            return savedSessions.compactMap { rec -> (session: MeetingSessionRecord, match: MeetingStore.SearchMatch?)? in
                if let ftsIds, !ftsIds.isEmpty {
                    let metadataHit = rec.title.lowercased().contains(q)
                        || rec.speakerNames.contains(where: { $0.lowercased().contains(q) })
                    if !ftsIds.contains(rec.id) && !metadataHit {
                        return nil
                    }
                }
                guard let m = MeetingStore.searchMatch(query: libQuery, in: rec) else { return nil }
                return (rec, m)
            }
        }.value
        guard !Task.isCancelled else { return }
        librarySearchResults = computed
        librarySearchCompletedQuery = libQuery

        // The ones with the words are on screen. The ones about the same thing go under them.
        guard let relatedSearch else { return }
        let exact = Set(computed.map(\.session.id))
        let found = await PageLoading.run { relatedSearch.find(libQuery, in: savedSessions, besides: exact) }
        guard !Task.isCancelled,
              let admitted = relatedSearch.admit(found, gate: store.relatedGate, sessions: store.meetingSessions)
        else { return }
        librarySearchRelated = admitted
    }

    private var canvasWithCoverLifecycle: some View {
        return activeCanvas
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                TabActivityObserver(
                    onChange: { active in
                        if active {
                            listCoverPrefetcher.pumpIfNeeded()
                        } else {
                            if !libraryOnly {
                                audioPlayer.stop()
                            }
                            listCoverPrefetcher.pauseAndClearQueue()
                        }
                    }
                )
            }
            .onAppear {
                if store.meetingSessions.isEmpty {
                    store.reloadMeetings()
                }
                if !libraryOnly {
                    syncAudioPlayerToSelectedMeeting()
                    if let previewSearch = store.previewTranscriptSearch { searchQuery = previewSearch }
                }
                listCoverPrefetcher.extraBusyCheck = { [store] in
                    store.isRecordingMeeting || store.isFinalizingMeeting || !store.finalizingMeetingIds.isEmpty
                }
            }
            .onDisappear {
                if !libraryOnly {
                    audioPlayer.stop()
                    transcriptCache = TranscriptLayoutCache()
                }
                listCoverPrefetcher.pauseAndClearQueue()
            }
            .onChange(of: store.config.meetingAlbumArtEnabled) { _, enabled in
                if !enabled { listCoverPrefetcher.pauseAndClearQueue() }
            }
            .onChange(of: store.isFinalizingMeeting) { _, isFinalizing in
                if !isFinalizing { listCoverPrefetcher.pumpIfNeeded() }
            }
            .onReceive(NotificationCenter.default.publisher(for: LocalImageGenerator.coverPaletteDidChangeNotification)) { note in
                handleCoverPaletteNotification(note)
            }
    }

    private func handleCoverPaletteNotification(_ note: Notification) {
        guard let path = note.object as? String else { return }
        let url = URL(fileURLWithPath: path, isDirectory: false)
        let parent = url.deletingLastPathComponent()
        guard LocalImageGenerator.meetingCoverURL(meetingDirectory: parent).lastPathComponent == url.lastPathComponent else { return }
        let directory = parent.path
        if let matching = store.meetingSessions.first(where: { session in
            guard !session.directoryPath.isEmpty else { return false }
            return session.directoryPath == directory
        }) {
            listCoverPrefetcher.markCoverUpdated(meetingId: matching.id)
        }
    }

    private var canvasWithMeetingAlerts: some View {
        canvasWithCoverLifecycle
            .sheet(isPresented: $showVoiceprintSync, onDismiss: { store.peopleVoices.gate.leave() }) {
                VoiceprintSyncSheet(store: store) { showVoiceprintSync = false }
            }
            .onChange(of: store.selectedMeetingDocument?.id) { _, id in
                guard !libraryOnly else { return }
                if activeMeetingCoverMeetingId != id {
                    clearActiveMeetingCoverState()
                }
                if id == nil {
                    transcriptCache = TranscriptLayoutCache()
                }
                syncAudioPlayerToSelectedMeeting()
                // A jump requested before this meeting was open (Home → Open Loops).
                if let pending = store.pendingMeetingJump {
                    if pending.meetingId == id {
                        store.meetingMomentJump = pending
                    } else if id != nil {
                        store.pendingMeetingJump = nil
                    }
                }
            }
            .onChange(of: audioPlayer.isAvailable) { _, ready in
                guard !libraryOnly, ready, let pending = store.pendingMeetingJump,
                      pending.meetingId == store.selectedMeetingDocument?.id
                else { return }
                // Audio finished loading after the transcript: now it can actually play.
                store.pendingMeetingJump = nil
                store.meetingMomentJump = MeetingMomentJump(
                    meetingId: pending.meetingId, timestampSeconds: pending.timestampSeconds,
                    segmentId: pending.segmentId, autoplay: pending.autoplay)
            }
            .onChange(of: store.selectedMeetingDocument?.endedAt) { _, _ in
                guard !libraryOnly else { return }
                syncAudioPlayerToSelectedMeeting()
            }
            .onChange(of: store.selectedMeetingDocument?.metrics.durationSeconds) { _, _ in
                guard !libraryOnly else { return }
                syncAudioPlayerToSelectedMeeting()
            }
            .onChange(of: store.isRecordingMeeting) { _, isRec in
                if isRec {
                    if !libraryOnly {
                        audioPlayer.reset()
                    }
                } else {
                    listCoverPrefetcher.pumpIfNeeded()
                }
            }
            .onChange(of: store.meetingMomentJump) { _, jump in
                guard !libraryOnly else { return }
                handleMomentJump(jump)
            }
            .task(id: librarySearchTaskKey) {
                await runLibrarySearch()
            }
            .onChange(of: store.librarySearchRequest, initial: true) { _, request in
                guard let request else { return }
                librarySearchQuery = request
                librarySearchOpen = true
                // Asked for once: not again when this view is made anew.
                DispatchQueue.main.async { store.librarySearchRequest = nil }
            }
            .alert(
                "Leave or end this room?",
                isPresented: $showHostLeaveOrEndDialog
            ) {
                Button("Leave Room") {
                    store.onStopMeeting?()
                }
                .keyboardShortcut(.defaultAction)
                Button("End Meeting for Everyone", role: .destructive) {
                    store.onEndRoomForAll?()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                let standbyName = store.collabRoom.participants.first(where: { $0.role == .standbyHost })?.displayName
                let count = store.collabRoom.participants.count
                Text(
                    standbyName.map {
                        "Leave to hand off hosting to \($0) so everyone else keeps recording (you’ll still get the full transcript when they finish), or end the meeting for all \(count) Yappers."
                    } ?? "Leave so everyone else keeps recording, or end the meeting for all \(count) Yappers."
                )
            }
            .alert(
                "Move meeting note to Trash?",
                isPresented: Binding(
                    get: { pendingDeleteSession != nil },
                    set: { if !$0 { pendingDeleteSession = nil } }
                ),
                presenting: pendingDeleteSession
            ) { session in
                Button("Cancel", role: .cancel) { pendingDeleteSession = nil }
                Button("Move to Trash", role: .destructive) {
                    store.onDeleteMeeting?(session.id)
                    pendingDeleteSession = nil
                }
            } message: { session in
                let photos = store.meetingPhotos(for: session.id).count
                Text(
                    "“\(session.title)” (audio, transcript, and notes) will be moved to the Trash."
                        + (photos == 0
                            ? ""
                            : " \(photos == 1 ? "The photo" : "The \(photos) photos") your iPhone sent for it will be deleted from this Mac."))
            }
            .alert(
                "Re-transcribe this meeting?",
                isPresented: Binding(
                    get: { pendingRetranscribeId != nil },
                    set: { if !$0 { pendingRetranscribeId = nil } }
                ),
                presenting: pendingRetranscribeId
            ) { meetingId in
                Button("Cancel", role: .cancel) { pendingRetranscribeId = nil }
                Button("Re-transcribe") {
                    store.onRefinalizeMeeting?(meetingId)
                    pendingRetranscribeId = nil
                }
            } message: { _ in
                Text("Re-runs diarization and speech recognition on the saved audio using your current language settings. Your Notes scratchpad is kept.")
            }
    }

    @ViewBuilder
    private var activeCanvas: some View {
        VStack(spacing: 0) {
            if libraryOnly {
                libraryCanvas
            } else if store.isRecordingMeeting && store.viewingLiveMeeting && !store.showingSpeakerProfiles {
                liveRecordingCanvas
            } else if store.showingSpeakerProfiles {
                if selectedProfileName != nil || isCreatingNewProfile {
                    speakerProfileEditorCanvas
                } else {
                    speakerProfilesListCanvas
                }
            } else if let doc = store.selectedMeetingDocument {
                meetingDetailCanvas(doc)
            } else if store.loadingMeetingDetail, store.selectedMeetingId != nil {
                ProgressView().controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let selId = store.selectedMeetingId,
                      let rec = store.meetingSessions.first(where: { $0.id == selId })
            {
                if rec.status == .completed && store.loadingMeetingDetail {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if rec.status == .finalizing {
                    finalizingCanvas(rec)
                } else {
                    interruptedCanvas(rec)
                }
            } else {
                libraryCanvas
            }
        }
    }

    // MARK: - Home Library & Quick-Start Composer

    private var libraryCanvas: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !embeddedInRightRail {
                if store.isRecordingMeeting {
                    // Active recording return banner when browsing past meetings mid-call.
                    Button {
                        store.selectMeeting(id: nil)
                        store.viewingLiveMeeting = true
                    } label: {
                        let bannerShape = RoundedRectangle(cornerRadius: 9, style: .continuous)
                        let tint: Color = store.isMeetingPaused ? .orange : .red
                        HStack(spacing: 8) {
                            Circle().fill(tint).frame(width: 7, height: 7)
                            Text("\(store.isMeetingPaused ? "Paused" : "Recording") \(MeetingFormatting.clock(store.meetingElapsedSeconds))")
                                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            if !store.meetingActiveTitle.isEmpty {
                                Text("· \(store.meetingActiveTitle)")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text("Return")
                                .onOneLine()
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Palette.accent)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(Palette.accent)
                                .offset(y: -0.5)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(bannerShape.fill(tint.opacity(scheme == .dark ? 0.16 : 0.09)))
                        .overlay(bannerShape.strokeBorder(tint.opacity(0.32), lineWidth: 0.6))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .padding(.bottom, 8)
                    if store.collabRoom.mergeSuggestion != nil {
                        SmartMergeBanner(store: store)
                            .padding(.horizontal, 14)
                            .padding(.bottom, 8)
                    }
                } else {
                    if showsNearbyRoomBanner {
                        NearbyRoomBanner(store: store)
                            .padding(.horizontal, 14)
                            .padding(.top, 10)
                            .transition(.opacity)
                    }
                    composerCard
                        .padding(.horizontal, 14)
                        .padding(.top, showsNearbyRoomBanner ? 8 : 10)
                        .padding(.bottom, store.meetingModelsReady ? 10 : 8)
                }

                MeetingWithContactsBar(store: store)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
                if showsAmbientStrip {
                    ambientStatusBar
                        .padding(.horizontal, 14)
                        .padding(.bottom, 8)
                }
            } else {
                // Option B: Record & Ambient live in the right rail; only transient collab banners sit above Meetings.
                if store.isRecordingMeeting, store.collabRoom.mergeSuggestion != nil {
                    SmartMergeBanner(store: store)
                        .padding(.horizontal, 14)
                        .padding(.top, 10)
                        .padding(.bottom, 4)
                } else if !store.isRecordingMeeting, showsNearbyRoomBanner {
                    NearbyRoomBanner(store: store)
                        .padding(.horizontal, 14)
                        .padding(.top, 10)
                        .padding(.bottom, 4)
                        .transition(.opacity)
                }
            }

            if !store.meetingModelsReady {
                meetingSetupBanner
                    .padding(.horizontal, 14)
                    .padding(.top, embeddedInRightRail ? 10 : 0)
                    .padding(.bottom, 8)
            }

            // MEETINGS stays clean: ambient moments live only on the Ambient Timeline.
            let savedSessions = store.homeLibrary.sessions
            let libQuery = librarySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            let matchedSessions: [(session: MeetingSessionRecord, match: MeetingStore.SearchMatch?)] = {
                if libQuery.isEmpty {
                    return []
                }
                if librarySearchCompletedQuery == libQuery {
                    return librarySearchResults + librarySearchRelated.shown(store.relatedGate).map { ($0.record, $0.match) }
                }
                // While the debounced background SQLite FTS5 + transcript search is running,
                // keep the list responsive with zero-I/O metadata filtering.
                let q = libQuery.lowercased()
                return savedSessions.compactMap { rec in
                    if rec.title.lowercased().contains(q)
                        || rec.speakerNames.contains(where: { $0.lowercased().contains(q) })
                    {
                        return (rec, nil)
                    }
                    return nil
                }
            }()

            if savedSessions.isEmpty {
                emptyLibraryState
            } else {
                let searchExpanded = librarySearchOpen || !libQuery.isEmpty
                HStack(spacing: 6) {
                    Text("Meetings")
                        .onOneLine()
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(libQuery.isEmpty ? "\(savedSessions.count)" : "\(matchedSessions.count) / \(savedSessions.count)")
                        .onOneLine()
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))

                    if searchExpanded {
                        HStack(spacing: 5) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                            StablePlaceholderTextField(
                                placeholder: "Search meetings…",
                                text: $librarySearchQuery,
                                font: .system(size: 11.5)
                            )
                            .focused($librarySearchFocused)
                            .onExitCommand {
                                librarySearchQuery = ""
                                librarySearchFocused = false
                                withAnimation(.snappy(duration: 0.18)) {
                                    librarySearchOpen = false
                                }
                            }
                            Button {
                                librarySearchQuery = ""
                                librarySearchFocused = false
                                withAnimation(.snappy(duration: 0.18)) {
                                    librarySearchOpen = false
                                }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Close search")
                        }
                        .padding(.horizontal, 7)
                        .frame(height: 22)
                        .frame(maxWidth: .infinity)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Surface.control(scheme))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
                        )
                        .transition(.opacity.combined(with: .move(edge: .trailing)))
                    } else {
                        Spacer(minLength: 4)
                    }

                    if store.isFinalizingMeeting && !searchExpanded {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.mini)
                            // In full or not at all: the spinner alone says it in a narrow list.
                            ViewThatFits(in: .horizontal) {
                                Text(store.meetingStatusMessage ?? "Finalizing…").fixedSize()
                                Text("Finalizing…").fixedSize()
                                Color.clear.frame(width: 0, height: 1)
                            }
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        }
                        .help(store.meetingStatusMessage ?? "Finalizing…")
                    }

                    if !searchExpanded {
                        Button {
                            withAnimation(.snappy(duration: 0.18)) {
                                librarySearchOpen = true
                            }
                            DispatchQueue.main.async {
                                librarySearchFocused = true
                            }
                        } label: {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .buttonStyle(ChipButtonStyle(selected: false))
                        .help("Search meetings (title, speakers, transcript)")
                        .accessibilityLabel("Search meetings")
                    }

                    if store.homeLibrary.completedCount >= 2 {
                        Button {
                            if isCombiningMeetings {
                                exitCombineMode()
                            } else {
                                isCombiningMeetings = true
                                selectedCombineIds = []
                                combineTitle = ""
                                combineErrorMessage = nil
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.triangle.merge")
                                    .font(.system(size: 10, weight: .semibold))
                                Text(isCombiningMeetings ? "Done" : "Combine")
                                    .font(.system(size: 10.5, weight: .medium))
                            }
                        }
                        .buttonStyle(ChipButtonStyle(selected: isCombiningMeetings))
                        .help("Combine 2 or more meetings into one longer meeting")
                    }
                    Button {
                        openSpeakerProfilesList(returnToMeetingId: nil)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "person.2")
                                .font(.system(size: 10, weight: .semibold))
                            Text("People")
                                .font(.system(size: 10.5, weight: .medium))
                            if !store.speakerProfiles.isEmpty {
                                Text("\(store.speakerProfiles.count)")
                                    .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(ChipButtonStyle(selected: false))
                    .help("People & Voices: who Yap knows, and the voices without a name")
                }
                .padding(.horizontal, 16)
                .padding(.top, embeddedInRightRail ? 10 : 0)
                .padding(.bottom, 6)

                if isCombiningMeetings {
                    combineMeetingsBar(savedSessions: savedSessions)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 8)
                }

                ScrollView {
                    LazyVStack(spacing: 0) {
                        if !libQuery.isEmpty && matchedSessions.isEmpty {
                            Text("No meetings match “\(libQuery)”.")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .padding(.top, 20)
                        } else if libQuery.isEmpty {
                            let dayGroups = store.homeLibrary.groups
                            if dayGroups.count > 1 {
                                ForEach(dayGroups, id: \.dayKey) { group in
                                    HStack(spacing: 7) {
                                        Text(group.label)
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .foregroundStyle(Color.primary.opacity(0.8))
                                        Text("\(group.sessions.count)")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(.tertiary)
                                        Spacer()
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.top, group.dayKey == dayGroups.first?.dayKey ? 6 : 16)
                                    .padding(.bottom, 6)

                                    ForEach(Array(group.sessions.enumerated()), id: \.element.id) { idx, session in
                                        let prevId = idx > 0 ? group.sessions[idx - 1].id : nil
                                        meetingLibraryRow(
                                            session,
                                            match: nil,
                                            query: "",
                                            showTopDivider: idx > 0,
                                            previousSessionId: prevId
                                        )
                                    }
                                }
                            } else {
                                ForEach(Array(savedSessions.enumerated()), id: \.element.id) { idx, session in
                                    meetingLibraryRow(
                                        session,
                                        showTopDivider: idx > 0,
                                        previousSessionId: idx > 0 ? savedSessions[idx - 1].id : nil
                                    )
                                }
                            }
                        } else {
                            ForEach(Array(matchedSessions.enumerated()), id: \.element.session.id) { idx, item in
                                let prevId = idx > 0 ? matchedSessions[idx - 1].session.id : nil
                                meetingLibraryRow(
                                    item.session,
                                    match: item.match,
                                    query: libQuery,
                                    showTopDivider: idx > 0,
                                    previousSessionId: prevId
                                )
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 14)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    /// Shown while Ambient runs, while it is still finalizing after being switched off,
    /// or when today already has moments to jump back into.
    private var showsAmbientStrip: Bool {
        store.ambientSnapshot.isRunningOrFinalizing || store.homeLibrary.todayCount > 0
    }

    private var ambientStatusBar: some View {
        let snap = store.ambientSnapshot
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let isMuted = snap.isPrivacyMuted
        let isFinalizingOff: Bool = {
            if case .finalizing = snap.phase { return true }
            return false
        }()
        let isCapturing = snap.isEnabled && !isMuted && snap.isCapturing
        let recordingRed = Color(red: 0.92, green: 0.27, blue: 0.23)
        let statusDotColor: Color = {
            if !snap.isEnabled || isMuted { return Color.secondary.opacity(0.45) }
            return isCapturing ? recordingRed : Color.green
        }()
        let headline: String = {
            if isFinalizingOff { return "Ambient · \(snap.phase.label)" }
            if snap.isEnabled { return "Ambient · \(snap.phase.label)" }
            return "Ambient · Off"
        }()
        let detail: String = {
            if isFinalizingOff {
                return "Mic off · \(snap.pendingSlicesCount) slice\(snap.pendingSlicesCount == 1 ? "" : "s") remaining"
            }
            let count = store.homeLibrary.todayCount
            let summary = count == 0 ? "" : "\(count) moment\(count == 1 ? "" : "s") today"
            if snap.isEnabled, !snap.routeReason.isEmpty {
                return summary.isEmpty ? snap.routeReason : "\(summary) · \(snap.routeReason)"
            }
            return summary
        }()
        return HStack(spacing: 8) {
            Button {
                store.selectedTab = .ambient
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(headline)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if !detail.isEmpty {
                            Text(detail)
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                    if isFinalizingOff {
                        ProgressView().controlSize(.mini).frame(width: 10, height: 10)
                    } else if isCapturing {
                        HStack(spacing: 4) {
                            Circle().fill(recordingRed).frame(width: 5.5, height: 5.5)
                            Text("Rec")
                                .onOneLine()
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(recordingRed)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(recordingRed.opacity(0.14)))
                    } else if snap.isActivelyListening {
                        Circle().fill(statusDotColor).frame(width: 5.5, height: 5.5)
                    }
                    Text("Timeline")
                        .onOneLine()
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Palette.accent)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Palette.accent)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open the Ambient Timeline")

            if snap.isEnabled {
                Button(isMuted ? "Resume" : "Mute") {
                    store.onSetAmbientPrivacyMute?(!isMuted, nil)
                }
                .buttonStyle(ChipButtonStyle(selected: isMuted))
                .help(isMuted ? "Resume ambient listening" : "Privacy mute — stops microphone immediately")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(shape.fill(Surface.card(scheme)))
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
    }

    /// A nearby Yapper is recording or hosting (and wasn't waved off with "Record Solo").
    private var showsNearbyRoomBanner: Bool {
        if case .failed = store.roomJoinPhase { return true }
        if store.roomJoinPhase != .idle { return true }
        return store.nearbyRooms.contains { !store.dismissedNearbyRoomIds.contains($0.id) }
    }

    private var collabSubtitle: String {
        let room = store.collabRoom
        let count = room.participants.count
        let who = "\(count) \(count == 1 ? "Yapper" : "Yappers")"
        switch room.phase {
        case .hosting: return "Room · \(who) · You’re hosting"
        case .standbyHost: return "Room · \(who) · Standby host"
        default: return "Room · \(who)\(room.hostName.map { " · Hosted by \($0)" } ?? "")"
        }
    }

    private var composerCard: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "note.text")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)

                TextField("Meeting title (optional)", text: $newTitle)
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
                .help(
                    store.meetingHotkeyDisplay.map { "Start recording a meeting (\($0))" }
                        ?? "Start recording a meeting (set a shortcut in Settings → Shortcuts)"
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Rectangle()
                .fill(Surface.faintHairline(scheme))
                .frame(height: 0.5)

            HStack(spacing: 6) {
                Button("Auto") {
                    store.updateConfig { $0.meetingCaptureAuto = true }
                }
                .buttonStyle(ChipButtonStyle(selected: store.config.meetingCaptureAuto))
                .help("Captures call audio when in a meeting, or uses your room mic for in-person talks (ignores music apps)")

                Button("Online Call") {
                    store.updateConfig {
                        $0.meetingCaptureAuto = false
                        $0.meetingCaptureMode = .dualChannel
                    }
                }
                .buttonStyle(ChipButtonStyle(selected: !store.config.meetingCaptureAuto && store.config.meetingCaptureMode == .dualChannel))
                .help("Always captures both your microphone ('You') and all system audio")

                Button("Room Mic") {
                    store.updateConfig {
                        $0.meetingCaptureAuto = false
                        $0.meetingCaptureMode = .singleMic
                    }
                }
                .buttonStyle(ChipButtonStyle(selected: !store.config.meetingCaptureAuto && store.config.meetingCaptureMode == .singleMic))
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

    private func combineMeetingsBar(savedSessions: [MeetingSessionRecord]) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let selected = savedSessions.filter { selectedCombineIds.contains($0.id) && $0.status == .completed }
        let totalDuration = selected.reduce(0.0) { $0 + $1.durationSeconds }
        let canCombine = selected.count >= 2 && !isRunningCombine

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.merge")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.accent)
                if selected.isEmpty {
                    Text("Select 2 or more meetings to combine")
                        .font(.system(size: 11.5, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(.primary)
                } else if selected.count == 1 {
                    Text("1 selected · pick at least 1 more")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                } else {
                    Text("\(selected.count) meetings · \(MeetingFormatting.clock(totalDuration)) total")
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                }
                Spacer(minLength: 4)
                Button("Cancel") { exitCombineMode() }
                    .buttonStyle(QuietButtonStyle())
                    .onOneLine()
                    .disabled(isRunningCombine)
                Button {
                    runCombineSelectedMeetings()
                } label: {
                    HStack(spacing: 5) {
                        if isRunningCombine {
                            ProgressView().controlSize(.mini)
                        }
                        Text(isRunningCombine ? "Combining…" : "Combine")
                    }
                }
                .buttonStyle(MatteButtonStyle(prominent: true))
                .disabled(!canCombine)
            }

            HStack(spacing: 8) {
                StablePlaceholderTextField(
                    placeholder: "Combined title (auto-generated if blank)",
                    text: $combineTitle,
                    font: .system(size: 11.5)
                )
                .padding(.horizontal, 8)
                .padding(.vertical, 4.5)
                .background(
                    RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                        .fill(Surface.control(scheme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                        .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
                )

                Button {
                    combineTrashOriginals.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: combineTrashOriginals ? "checkmark.square.fill" : "square")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(combineTrashOriginals ? Palette.accent : .secondary)
                        Text("Trash originals")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .help("Move the original meetings to Trash after combining (otherwise originals are kept)")
            }

            if let err = combineErrorMessage, !err.isEmpty {
                Text(err)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(shape.fill(Surface.card(scheme)))
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
    }

    private func exitCombineMode() {
        isCombiningMeetings = false
        selectedCombineIds = []
        combineTitle = ""
        combineErrorMessage = nil
        isRunningCombine = false
    }

    private func runCombineSelectedMeetings() {
        let ids = Array(selectedCombineIds)
        guard ids.count >= 2, !isRunningCombine else { return }
        isRunningCombine = true
        combineErrorMessage = nil
        let customTitle = combineTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        store.onCombineMeetings?(
            ids,
            customTitle.isEmpty ? nil : customTitle,
            combineTrashOriginals
        ) { result in
            isRunningCombine = false
            switch result {
            case .success:
                exitCombineMode()
            case .failure(let error):
                combineErrorMessage = error.localizedDescription
            }
        }
    }

    private func meetingLibraryRow(
        _ session: MeetingSessionRecord,
        match: MeetingStore.SearchMatch? = nil,
        query: String = "",
        showTopDivider: Bool = false,
        previousSessionId: String? = nil
    ) -> some View {
        let hovered = hoveredMeetingId == session.id
        let previousHovered = previousSessionId != nil && hoveredMeetingId == previousSessionId
        let isEligibleForCombine = session.status == .completed
        let isSelectedForCombine = isCombiningMeetings && selectedCombineIds.contains(session.id)
        let prevSelectedForCombine = isCombiningMeetings && (previousSessionId.map { selectedCombineIds.contains($0) } ?? false)
        let showArtColumn = store.config.meetingAlbumArtEnabled
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let stamp = store.homeLibrary.stamps[session.id] ?? MeetingFormatting.shortDateTime(session.createdAt)
        let rowCoverURL: URL? = (showArtColumn && !session.directoryPath.isEmpty)
            ? LocalImageGenerator.meetingCoverURL(meetingDirectory: URL(fileURLWithPath: session.directoryPath, isDirectory: true))
            : nil
        let rowRevision = listCoverPrefetcher.coverRevisions[session.id] ?? 0
        let isRowPainting = (listCoverPrefetcher.activeMeetingId == session.id)
        let rowPalette = rowCoverURL.flatMap { CoverColorPalette.memoryPalette(at: $0) }
        let fallbackTriad = CoverFallbackGradient.triad(forMeetingTitle: session.title, id: session.id)
        let hoverPrimary: Color = rowPalette.map {
            $0.clampedWashRGB($0.dominant, isDark: scheme == .dark).swiftUIColor
        } ?? fallbackTriad.1
        let shouldDrawDivider = showTopDivider && !hovered && !previousHovered && !isSelectedForCombine && !prevSelectedForCombine

        return VStack(spacing: 0) {
            if showTopDivider {
                Rectangle()
                    .fill(shouldDrawDivider ? Surface.faintHairline(scheme) : Color.clear)
                    .frame(height: 0.5)
                    .padding(.leading, showArtColumn ? (isCombiningMeetings ? 96 : 69) : 10)
                    .padding(.trailing, 10)
                    .animation(.easeOut(duration: 0.15), value: shouldDrawDivider)
            }

            Button {
                if isCombiningMeetings {
                    guard isEligibleForCombine else { return }
                    if selectedCombineIds.contains(session.id) {
                        selectedCombineIds.remove(session.id)
                    } else {
                        selectedCombineIds.insert(session.id)
                    }
                } else {
                    // The words are not in a related one: searching it for them would find nothing.
                    openMeeting(
                        session.id, initialSearchQuery: match?.snippet != nil && match?.isRelated != true ? query : "")
                }
            } label: {
                HStack(spacing: 13) {
                    if isCombiningMeetings {
                        Image(systemName: isSelectedForCombine ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(isSelectedForCombine ? Palette.accent : .secondary.opacity(0.6))
                            .frame(width: 20, height: 20)
                    }

                    if showArtColumn {
                        MeetingRowSleeve(
                            url: rowCoverURL, revision: rowRevision,
                            canGenerate: store.imageModelAvailable, generating: isRowPainting,
                            fallback: fallbackTriad
                        ) {
                            enqueueMissingCover(session)
                        }
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            if session.isPinned {
                                Image(systemName: "pin.fill")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(Palette.accent)
                                    .help("Pinned — audio is protected from automatic disk cleanup")
                            }
                            Text(session.title)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if session.isAmbient {
                                statusPill("Ambient", color: .secondary)
                            }
                            if session.status == .finalizing {
                                statusPill("Finalizing", color: Palette.accent)
                            } else if session.status == .interrupted {
                                statusPill("Recover", color: .orange)
                            } else if let badge = match?.badge {
                                statusPill(badge, color: match?.isRelated == true ? .secondary : Palette.accent)
                                    .help(match?.isRelated == true ? "About the same thing, in other words" : badge)
                            }
                        }
                        let speakerMeta = !session.speakerNames.isEmpty
                            ? session.speakerNames.prefix(3).joined(separator: ", ")
                            : "\(session.speakerCount) \(session.speakerCount == 1 ? "speaker" : "speakers")"
                        let metaParts: [String] = [
                            stamp.isEmpty ? nil : stamp,
                            MeetingFormatting.clock(session.durationSeconds),
                            speakerMeta,
                            session.wordCount > 0 ? "\(session.wordCount) words" : nil,
                        ].compactMap { $0 }
                        Text(metaParts.joined(separator: " · "))
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if let snippet = match?.snippet, !snippet.isEmpty {
                            Text(snippet)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary.opacity(0.9))
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 6)

                    if session.isCollaborative {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(Palette.accent)
                                .frame(width: 5, height: 5)
                            Text(session.collabParticipantCount > 1
                                ? "\(session.collabParticipantCount) Yappers"
                                : "Room")
                                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.primary.opacity(0.85))
                        }
                        .padding(.horizontal, 9)
                        .frame(height: 20)
                        .background(Capsule().fill(Surface.control(scheme)))
                        .overlay(Capsule().strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
                        .help("Collaborative multi-Mac room meeting")
                    }

                    if !isCombiningMeetings {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.primary.opacity(hovered ? 0.55 : 0.22))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(minHeight: 58)
                .background {
                    if isSelectedForCombine {
                        shape.fill(Palette.accent.opacity(scheme == .dark ? 0.14 : 0.08))
                    } else if hovered {
                        ZStack {
                            shape.fill(scheme == .dark ? Color.white.opacity(0.032) : Color.black.opacity(0.024))
                            shape.fill(
                                LinearGradient(
                                    stops: [
                                        .init(color: hoverPrimary.opacity(scheme == .dark ? 0.12 : 0.09), location: 0.0),
                                        .init(color: hoverPrimary.opacity(scheme == .dark ? 0.04 : 0.025), location: 0.34),
                                        .init(color: Color.clear, location: 0.55),
                                    ],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                        }
                    }
                }
                .overlay(
                    shape.strokeBorder(
                        isSelectedForCombine
                            ? Palette.accent.opacity(0.45)
                            : (hovered ? Surface.hairline(scheme).opacity(0.75) : Color.clear),
                        lineWidth: isSelectedForCombine ? 0.75 : 0.5
                    )
                )
                .animation(.easeOut(duration: 0.15), value: hovered)
                .opacity(isCombiningMeetings && !isEligibleForCombine ? 0.45 : 1)
                .contentShape(shape)
            }
            .buttonStyle(.plain)
            .onHover { hoveredMeetingId = $0 ? session.id : (hoveredMeetingId == session.id ? nil : hoveredMeetingId) }
        }
        .onDisappear {
            listCoverPrefetcher.rowDisappeared(id: session.id)
        }
        .contextMenu {
            if session.status != .recording && session.status != .finalizing {
                Button(session.isPinned ? "Unpin Meeting" : "Pin Meeting (Keep Audio Forever)") {
                    store.onTogglePinMeeting?(session.id, !session.isPinned)
                }
                Button("Resume Recording") {
                    audioPlayer.reset()
                    store.onResumeMeeting?(session.id)
                }
                .disabled(store.isRecordingMeeting || store.isFinalizingMeeting)
                if session.status == .completed {
                    Button("Combine with Another Meeting…") {
                        isCombiningMeetings = true
                        selectedCombineIds = [session.id]
                        combineTitle = ""
                        combineErrorMessage = nil
                    }
                }
                if session.status == .interrupted || session.status == .failed {
                    Button("Recover & Transcribe") {
                        store.onRefinalizeMeeting?(session.id)
                    }
                } else {
                    Button("Re-transcribe…") {
                        pendingRetranscribeId = session.id
                    }
                    .disabled(store.isRecordingMeeting || store.isFinalizingMeeting)
                }
            }
            Button("Reveal in Finder") {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: session.directoryPath)
            }
            if session.status != .recording && session.status != .finalizing {
                Divider()
                Button("Move to Trash…", role: .destructive) {
                    pendingDeleteSession = session
                }
            }
        }
    }

    private func enqueueMissingCover(_ session: MeetingSessionRecord) {
        guard session.status == .completed,
              !session.id.hasPrefix("preview-"),
              !session.directoryPath.isEmpty,
              store.previewMeetingCoverURL == nil,
              store.previewAudioState == nil,
              store.previewTimeline == nil,
              store.previewTranscriptSearch == nil,
              store.imageModelAvailable
        else { return }
        listCoverPrefetcher.rowAppeared(MeetingCoverPrefetchItem(
            id: session.id,
            title: session.title,
            directoryPath: session.directoryPath,
            createdAt: session.createdAt,
            durationSeconds: session.durationSeconds,
            speakerCount: session.speakerCount,
            wordCount: session.wordCount
        ))
    }

    private var emptyLibraryState: some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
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
                .frame(maxWidth: 380)
                .fixedSize(horizontal: false, vertical: true)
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
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 20)
    }

    // MARK: - Live Recording Canvas

    private var liveDeckStyle: HardwareDeckStyle {
        store.meetingDeckPreview?.style ?? HardwareDeckStyle.resolve(deckStyleRaw)
    }

    private var playbackDeckStyle: HardwareDeckStyle {
        store.playbackDeckPreviewStyle ?? HardwareDeckStyle.resolve(deckStyleRaw)
    }

    /// Where a header begins beside a deck column `deckWidth` wide: clear of the traffic lights
    /// when the column does not already cover them.
    private func headerLeadingInset(beside deckWidth: CGFloat) -> CGFloat {
        guard let windowChrome else { return 12 }
        return max(12, windowChrome.leadingInset - deckWidth)
    }

    private func stopLiveMeeting() {
        if store.collabRoom.phase == .hosting && store.collabRoom.participants.count >= 2 {
            showHostLeaveOrEndDialog = true
        } else {
            store.onStopMeeting?()
        }
    }

    /// The meeting being recorded: its deck in the style chosen in Settings, beside its notes.
    /// Files dropped anywhere on it are attached at the meeting's clock.
    private var liveRecordingCanvas: some View {
        GeometryReader { geo in
            let style = liveDeckStyle
            let chromeHeight = windowChrome?.barHeight ?? 0
            let layout = DeckLayout.resolve(
                design: style.meetingDesignSize,
                available: CGSize(width: geo.size.width, height: geo.size.height - chromeHeight),
                reserve: 300, collapsed: deckFolded && store.meetingDeckPreview == nil)
            let deck = DeckTheme.resolve(style, scheme: scheme)
            HStack(spacing: 0) {
                LiveMeetingDeckColumn(
                    store: store, attachments: store.attachments, layout: layout, style: style,
                    topInset: chromeHeight,
                    onStop: { stopLiveMeeting() },
                    onOpenPhoto: { deckLightboxPhoto = $0 },
                    onExpand: {
                        withAnimation(.easeOut(duration: 0.18)) { deckFolded = false }
                        DeckWindow.grow(toFit: CGSize(
                            width: style.meetingDesignSize.width, height: style.meetingDesignSize.height))
                    })
                DeckSeam(deck: deck, vertical: true)
                liveRecordingContent(
                    deckIsFull: layout != .rail,
                    deckWidth: LiveMeetingDeckColumn.width(layout, style: style) + 1.5)
            }
        }
        .overlay {
            if liveDropTargeted {
                DeckDropHighlight(label: "Drop to attach at \(MeetingFormatting.clock(store.meetingElapsedSeconds))")
                    .padding(8)
            }
        }
        .onDrop(of: AttachmentDrop.types, isTargeted: $liveDropTargeted) { providers in
            AttachmentDrop.handle(providers) { urls in store.attachToLive(urls: urls) }
        }
        .overlay(alignment: .bottomTrailing) { MeetingAttachmentNotice(attachments: store.attachments) }
        .background { QuickCaptureShortcutButton(store: store) }
        .mediaViewer($deckLightboxPhoto, store: store, previews: store.meetingPhotoPreviewImages)
        .animation(.easeOut(duration: 0.15), value: liveDropTargeted)
    }

    /// Everything beside the deck: the header, the title and the notes or the live transcript.
    /// With the deck drawn in full, Stop and Pause are its keys and the visuals are its strip.
    private func liveRecordingContent(deckIsFull: Bool, deckWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // Compact live header with Back to Meetings, elapsed pill, live meters, and red Stop
            // A narrow pane drops words before it squeezes any: what each key does stays in its glyph.
            ViewThatFits(in: .horizontal) {
                ForEach(LiveHeaderDetail.allCases, id: \.self) { detail in
                    liveHeader(deckIsFull: deckIsFull, detail: detail)
                }
            }
            .padding(.leading, headerLeadingInset(beside: deckWidth))
            .padding(.trailing, 12)
            .frame(height: windowChrome?.barHeight)
            .padding(.top, windowChrome == nil ? 10 : 0)
            .padding(.bottom, windowChrome == nil ? 6 : 2)

            if store.meetingSystemAudioWarning && dismissedAudioWarningSessionId != store.activeMeetingId {
                permissionWarningBanner
                    .padding(.bottom, 6)
            }

            // Clickable live meeting title + active capture mode subtitle
            VStack(alignment: .leading, spacing: 2) {
                if editingLiveTitle {
                    HStack(spacing: 6) {
                        TextField("Meeting title", text: $draftTitle)
                            .textFieldStyle(.plain)
                            .font(.system(size: 14, weight: .semibold))
                            .focused($titleFieldFocused)
                            .onSubmit { commitLiveTitleRename() }
                            .onExitCommand { editingLiveTitle = false }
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
                        Button("Save") { commitLiveTitleRename() }
                            .buttonStyle(ChipButtonStyle(selected: true))
                        Button("Cancel") { editingLiveTitle = false }
                            .buttonStyle(ChipButtonStyle(selected: false))
                    }
                } else {
                    Button {
                        draftTitle = store.meetingActiveTitle
                        editingLiveTitle = true
                        titleFieldFocused = true
                    } label: {
                        HStack(spacing: 6) {
                            Text(store.meetingActiveTitle.isEmpty ? "Meeting" : store.meetingActiveTitle)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Image(systemName: "pencil")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Click to rename meeting")
                }

                Group {
                    if store.collabRoom.isInLiveRoom {
                        Text("\(collabSubtitle) · Notes stay on this Mac")
                    } else {
                        Text(store.meetingActiveCaptureMode == .dualChannel ? "Mic + system audio" : "Room mic")
                    }
                }
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)

            // Whiteboards, slides and photos the paired iPhone took for this meeting, as they arrive.
            // With the deck drawn in full they are its Attached Visuals strip instead.
            let livePhotos = store.meetingPhotos(for: store.activeMeetingId)
            if !deckIsFull, !livePhotos.isEmpty {
                MeetingSyncedPhotosBar(photos: livePhotos, previewImages: store.meetingPhotoPreviewImages)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 9)
            }
            if !deckIsFull {
                MeetingLocalAttachmentsBar(attachments: store.attachments, meetingId: store.activeMeetingId)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 9)
            }

            if store.collabRoom.isInLiveRoom {
                CollabParticipantBar(store: store)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            } else if store.collabRoom.mergeSuggestion != nil {
                SmartMergeBanner(store: store)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }

            // Only show Notes/Transcript tab switcher if the quiet live transcript rail isn't open side-by-side.
            if !sideBySideNotesActive {
                HStack(spacing: 5) {
                    ForEach(LivePane.allCases, id: \.self) { pane in
                        Button(pane.rawValue) {
                            livePane = pane
                        }
                        .buttonStyle(ChipButtonStyle(selected: livePane == pane))
                    }
                    Spacer()
                    if livePane == .transcript, AppleOfflineTranslator.isSupported { BilingualSubtitleToggle(store: store) }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            }

            Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)

            if sideBySideNotesActive || livePane == .notes {
                VStack(spacing: 0) {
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
                        placeholder: "Add notes"
                    )
                    Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)
                    ViewThatFits(in: .horizontal) {
                        notesFooter(deckIsFull: deckIsFull, bookmarkTitle: true, dictateHint: true)
                        notesFooter(deckIsFull: deckIsFull, bookmarkTitle: false, dictateHint: true)
                        notesFooter(deckIsFull: deckIsFull, bookmarkTitle: true, dictateHint: false)
                        notesFooter(deckIsFull: deckIsFull, bookmarkTitle: false, dictateHint: false)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 38)
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            if store.meetingLiveSegments.isEmpty {
                                Text(
                                    store.isMeetingPaused
                                        ? "Paused"
                                        : "Listening…"
                                )
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .padding(.top, 20)
                            }
                            ForEach(store.meetingLiveSegments) { seg in
                                let segColor = speakerColor(forLabel: seg.speakerLabel, fallbackIndex: 1, isYou: seg.speakerId == "YOU")
                                VStack(alignment: .leading, spacing: 2.5) {
                                    HStack(spacing: 6) {
                                        Circle()
                                            .fill(segColor)
                                            .frame(width: 6, height: 6)
                                        Text(seg.speakerLabel)
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(segColor)
                                        Text(MeetingFormatting.clock(seg.start))
                                            .font(.system(size: 10.5).monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(seg.text)
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(seg.isProvisional ? .secondary : .primary)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .bilingualSubtitle(for: seg, sessionID: store.activeMeetingId ?? "", isAmbient: false, size: 12)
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
            }
        }
    }

    /// The keys under the live notes. The hint gives way to the keys, and a key's word to its glyph.
    private func notesFooter(deckIsFull: Bool, bookmarkTitle: Bool, dictateHint: Bool) -> some View {
        HStack(spacing: 7) {
            Button {
                store.activeMeetingNotes = MeetingStore.appendingTimestampLine(
                    clock: MeetingFormatting.clock(store.meetingElapsedSeconds), to: store.activeMeetingNotes)
                if let id = store.activeMeetingId {
                    store.onSaveMeetingNotes?(id, store.activeMeetingNotes)
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "plus")
                        .font(.system(size: 8, weight: .bold))
                    Text(MeetingFormatting.clock(store.meetingElapsedSeconds))
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                }
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            .help("Start a new line stamped with the meeting clock")
            .accessibilityLabel("Insert timestamp")
            // With the deck drawn in full, this is its Mark key.
            if !deckIsFull {
                Button {
                    store.onAddMeetingMoment?(false)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "bookmark")
                        if bookmarkTitle { Text("Bookmark") }
                    }
                    .font(.system(size: 10, weight: .medium))
                }
                .buttonStyle(ChipButtonStyle(selected: false))
                .accessibilityLabel("Bookmark")
                .help("Bookmark this moment; Yap drafts a one-line note from what was said")
            }
            Spacer(minLength: 8)
            if dictateHint {
                HStack(spacing: 5) {
                    Text(store.hotkeyDisplay)
                        .onOneLine()
                        .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Surface.control(scheme))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
                        )
                    Text("Dictate")
                        .onOneLine()
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// How much the live header says, from all of it down to the least a narrow pane has room for.
    private enum LiveHeaderDetail: Int, CaseIterable, Comparable {
        case full
        case noBackTitle
        /// A paused clock is only the clock, in orange, and Muted is a glyph.
        case shortStatus
        /// Pause is a glyph.
        case keyGlyphs
        /// Stop is a glyph too.
        case stopGlyph
        /// Without the clock, which is also under the notes.
        case least

        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    /// `‹ Meetings`, or only the chevron where there is no room for the word.
    private func meetingsBackLabel(_ title: String?) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "chevron.left")
                .font(.system(size: 10.5, weight: .semibold))
                .offset(y: -0.5)
            if let title {
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .onOneLine()
            }
        }
        .foregroundStyle(.secondary)
        .contentShape(Rectangle())
    }

    private func liveHeader(deckIsFull: Bool, detail: LiveHeaderDetail) -> some View {
        HStack(spacing: 8) {
            Button {
                store.viewingLiveMeeting = false
            } label: {
                meetingsBackLabel(detail == .full ? "Meetings" : nil)
            }
            .buttonStyle(QuietButtonStyle())
            .help("Browse saved meetings while recording continues")
            .accessibilityLabel("Meetings")

            // The deck keeps the clock. Here it stands only without one, or to say who paused.
            let badgeTint: Color = store.isMeetingPaused ? .orange : .red
            let pausedByName = store.isMeetingPaused && store.collabRoom.isInLiveRoom
                && store.collabRoom.pausedByName?.isEmpty == false
            if (!deckIsFull || pausedByName) && detail != .least {
            HStack(spacing: 5) {
                Circle()
                    .fill(badgeTint)
                    .frame(width: 6.5, height: 6.5)
                if store.isMeetingPaused {
                    let clock = MeetingFormatting.clock(store.meetingElapsedSeconds)
                    let pausedLabel: String = {
                        if store.collabRoom.isInLiveRoom, let who = store.collabRoom.pausedByName, !who.isEmpty {
                            return detail <= .noBackTitle ? "Paused by \(who) · \(clock)" : clock
                        }
                        return detail <= .noBackTitle ? "Paused · \(clock)" : clock
                    }()
                    Text(pausedLabel)
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Color.orange)
                        .onOneLine()
                } else {
                    Text(MeetingFormatting.clock(store.meetingElapsedSeconds))
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                        .onOneLine()
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(badgeTint.opacity(scheme == .dark ? 0.22 : 0.12), in: Capsule())
            }

            // In a room the participant bar has the Mute chip.
            if store.isMeetingMicMuted && !store.collabRoom.isInLiveRoom {
                Button {
                    store.onToggleCollabMute?()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "mic.slash.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                        if detail <= .noBackTitle { Text("Muted") }
                    }
                }
                .buttonStyle(ChipButtonStyle(selected: true))
                .help("Your microphone is muted. Call audio is still recorded. Click to unmute.")
                .accessibilityLabel("Unmute my mic")
            }

            Spacer(minLength: 4)

            if !deckIsFull {
            if !sideBySideNotesActive {
                liveLevelMeters
            }

            Button {
                store.onTogglePauseMeeting?()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: store.isMeetingPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 9.5, weight: .bold))
                    if detail <= .shortStatus {
                        Text(store.isMeetingPaused ? "Resume" : "Pause")
                            .font(.system(size: 11.5, weight: .semibold))
                            .onOneLine()
                    }
                }
                .foregroundStyle(store.isMeetingPaused ? Color.orange : Color.primary.opacity(0.85))
                .padding(.horizontal, 9)
                .frame(height: 25)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(
                            store.isMeetingPaused
                                ? Color.orange.opacity(scheme == .dark ? 0.20 : 0.14)
                                : Surface.control(scheme)
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(
                            store.isMeetingPaused
                                ? Color.orange.opacity(0.45)
                                : Surface.hairline(scheme),
                            lineWidth: 0.6
                        )
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(store.isMeetingPaused ? "Resume" : "Pause")
            .help(
                store.collabRoom.isInLiveRoom
                    ? (store.isMeetingPaused ? "Resume recording for everyone in the room" : "Pause recording for everyone in the room")
                    : (store.isMeetingPaused ? "Resume recording audio" : "Pause / mute recording without ending the meeting")
            )

            Button {
                stopLiveMeeting()
            } label: {
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(Color.white)
                        .frame(width: 7, height: 7)
                    if detail <= .keyGlyphs {
                        Text(stopLabel)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .onOneLine()
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 25)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.red))
            }
            .buttonStyle(.plain)
            .help(stopHelp)
            .accessibilityLabel(stopLabel)
            }
        }
    }

    private var stopLabel: String {
        switch store.collabRoom.phase {
        case .hosting:
            return store.collabRoom.participants.count >= 2 ? "Leave" : "End Room"
        case .standbyHost, .peer: return "Leave"
        default: return "Stop"
        }
    }

    private var stopHelp: String {
        switch store.collabRoom.phase {
        case .hosting:
            if store.collabRoom.participants.count >= 2 {
                return "Leave the room (others keep recording) or end the meeting for everyone"
            }
            return "End the room; Yap builds one transcript from every mic and shares it"
        case .standbyHost, .peer: return "Leave the room; your recording is kept and upgrades to the full transcript when it’s ready"
        default: return "Stop recording and run speaker diarization"
        }
    }

    // MARK: - Saved Meeting Detail Canvas

    private func detailActions(_ doc: MeetingTranscriptDocument, resumeTitle: Bool, copyTitle: Bool) -> some View {
        HStack(spacing: 6) {
            Button {
                audioPlayer.reset()
                store.onResumeMeeting?(doc.id)
            } label: {
                HStack(spacing: 4) {
                    Circle()
                        .fill(Color(red: 0.90, green: 0.24, blue: 0.20))
                        .frame(width: 6, height: 6)
                    if resumeTitle { Text("Resume") }
                }
            }
            .buttonStyle(MatteButtonStyle())
            .disabled(store.isRecordingMeeting || store.isFinalizingMeeting)
            .accessibilityLabel("Resume")
            .help("Continue recording into this meeting (appends new audio & re-transcribes)")

            Button {
                copyMeetingContent(combinedMarkdown(for: doc, notes: store.selectedMeetingNotes))
            } label: {
                HStack(spacing: 4) {
                    if copiedMeetingFeedback {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Palette.accent)
                    } else if !copyTitle {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    if copyTitle { Text(copiedMeetingFeedback ? "Copied" : "Copy") }
                }
            }
            .buttonStyle(MatteButtonStyle())
            .accessibilityLabel(copiedMeetingFeedback ? "Copied" : "Copy")
            .help("Copy Notes & Transcript as Markdown")
        }
    }

    /// The first `limit` speakers in their lane colours, how many more there are, and the mood.
    private func speakerLegend(
        _ doc: MeetingTranscriptDocument, limit: Int, mood: String, palette: CoverColorPalette?, accent: Color
    ) -> some View {
        HStack(spacing: 12) {
            ForEach(Array(doc.speakers.prefix(limit).enumerated()), id: \.element.id) { idx, spk in
                HStack(spacing: 5) {
                    Circle()
                        .fill(meetingDetailSpeakerColor(
                            for: doc,
                            speaker: spk,
                            index: idx,
                            palette: palette
                        ))
                        .frame(width: 6, height: 6)
                    Text(doc.resolvedLabel(for: spk.id))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.92))
                        .lineLimit(1)
                }
            }
            if doc.speakers.count > limit {
                Text("+\(doc.speakers.count - limit)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .onOneLine()
                    .foregroundStyle(.secondary)
            }
            if !mood.isEmpty {
                if !doc.speakers.isEmpty {
                    Rectangle()
                        .fill(Surface.hairline(scheme))
                        .frame(width: 1, height: 11)
                }
                Text(mood)
                    .font(.system(size: 11.5))
                    .foregroundStyle(accent)
                    .lineLimit(1)
            }
        }
    }

    private func meetingDetailCanvas(_ doc: MeetingTranscriptDocument) -> some View {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let previewCoverURL = store.previewMeetingCoverURL
        let diskCoverURL = LocalImageGenerator.meetingCoverURL(meetingDirectory: MeetingStore.sessionDirectory(id: doc.id))
        let resolvedCover = MeetingCoverStateResolver.memory(
            forMeetingId: doc.id,
            active: MeetingCoverActiveState(
                meetingId: activeMeetingCoverMeetingId,
                image: activeMeetingCoverImage,
                path: activeMeetingCoverPath,
                palette: activeMeetingCoverPalette,
                caption: activeMeetingCoverCaption
            ),
            albumArtEnabled: store.config.meetingAlbumArtEnabled,
            previewCoverURL: previewCoverURL,
            diskCoverURL: diskCoverURL
        )
        let isGeneratingThisCover = (generatingCoverMeetingId == doc.id)
        let resolvedDetailPalette = resolvedCover.palette
        let layoutKey = "\(store.documentRevision)|\(doc.id)|\(query)|\(selectedSpeakerFilter ?? "")"
        let layout = transcriptCache.key == layoutKey ? transcriptCache : TranscriptLayoutCache()
        let filteredSegments = layout.filteredSegments

        return GeometryReader { geo in
        let deckStyle = playbackDeckStyle
        let chromeHeight = windowChrome?.barHeight ?? 0
        // The platter needs the transcript beside it: with Notes open instead, it stands down.
        let deckLayout: DeckLayout = sideBySideNotesActive || detailPane == .transcript
            ? DeckLayout.resolve(
                design: deckStyle.playbackDesignSize,
                available: CGSize(width: geo.size.width, height: geo.size.height - chromeHeight), reserve: 460)
            : .rail
        let deckWidth = PlaybackDeckColumn.width(deckLayout, style: deckStyle)
        HStack(spacing: 0) {
        SavedMeetingPlaybackDeck(
            store: store, attachments: store.attachments, audioPlayer: audioPlayer, doc: doc,
            layout: deckLayout, style: deckStyle, topInset: chromeHeight,
            onReveal: { time in revealTranscriptTurn(at: time, in: layout.timelineIndex) },
            onOpenPhoto: { deckLightboxPhoto = $0 })
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
            // Header row: Back + inline-editable Title + Copy + Overflow menu
            HStack(spacing: 6) {
                Button {
                    closeMeetingDetail()
                } label: {
                    ViewThatFits(in: .horizontal) {
                        meetingsBackLabel("Meetings")
                        meetingsBackLabel(nil)
                    }
                }
                .buttonStyle(QuietButtonStyle())
                .accessibilityLabel("Meetings")
                .frame(maxWidth: .infinity, alignment: .leading)

                Menu {
                    Button(store.selectedMeetingHasAgentPanels ? "Copy Markdown (Notes + Panels + Transcript)" : "Copy Markdown (Notes + Transcript)") {
                        copyMeetingContent(combinedMarkdown(for: doc, notes: store.selectedMeetingNotes))
                    }
                    Button("Copy Plain Text") {
                        copyMeetingContent(plainTextExport(for: doc, notes: store.selectedMeetingNotes))
                    }
                    Button("Copy Transcript Only") {
                        copyMeetingContent(doc.renderMarkdown())
                    }
                    Divider()
                    Button("Manage Speakers…") {
                        openSpeakerProfilesList(returnToMeetingId: doc.id)
                    }
                    Button(doc.isPinned ? "Unpin Meeting" : "Pin Meeting (Keep Audio Forever)") {
                        store.onTogglePinMeeting?(doc.id, !doc.isPinned)
                    }
                    Button("Resume Recording") {
                        audioPlayer.reset()
                        store.onResumeMeeting?(doc.id)
                    }
                    .disabled(store.isRecordingMeeting || store.isFinalizingMeeting)
                    if store.homeLibrary.completedCount >= 2 {
                        Button("Combine with Another Meeting…") {
                            let currentId = doc.id
                            closeMeetingDetail()
                            isCombiningMeetings = true
                            selectedCombineIds = [currentId]
                            combineTitle = ""
                            combineErrorMessage = nil
                        }
                    }
                    if store.rewriteEngineAvailable {
                        Button("Generate Title") {
                            store.onGenerateMeetingTitle?(doc.id)
                        }
                    }
                    Button("Reveal in Finder") {
                        let dir = MeetingStore.sessionDirectory(id: doc.id).path
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: dir)
                    }
                    Button("Re-transcribe…") {
                        pendingRetranscribeId = doc.id
                    }
                    .disabled(store.isRecordingMeeting || store.isFinalizingMeeting)
                    Divider()
                    Button("Move to Trash…", role: .destructive) {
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

                // Resume and Copy are in the menu beside them too, by name.
                ViewThatFits(in: .horizontal) {
                    detailActions(doc, resumeTitle: true, copyTitle: true)
                    detailActions(doc, resumeTitle: true, copyTitle: false)
                    detailActions(doc, resumeTitle: false, copyTitle: false)
                }
                .layoutPriority(1)

                if sideBySideNotesActive && !store.showsSavedMeetingCompanionRail {
                    companionRailToggleButton
                }
            }
            .padding(.leading, headerLeadingInset(beside: deckWidth))
            .padding(.trailing, 12)
            .frame(height: windowChrome?.barHeight)
            .padding(.top, windowChrome == nil ? 12 : 0)
            .padding(.bottom, windowChrome == nil ? 6 : 2)

            // Hero: 92×92 frameless sleeve + 22 pt title + metadata + speaker & mood readout
            let resolvedCoverImage = resolvedCover.image
            let resolvedCoverPalette = resolvedCover.palette
            let resolvedCoverCaption = resolvedCover.caption
            let showDetailSleeve = store.config.meetingAlbumArtEnabled
                && (resolvedCoverImage != nil || store.imageModelAvailable || previewCoverURL != nil)
            let meetingFallbackTriad = CoverFallbackGradient.triad(forMeetingTitle: doc.title, id: doc.id)
            let meetingFallbackColors = (meetingFallbackTriad.0, meetingFallbackTriad.1)
            let moodReadout = layout.moodReadout
            let coverAccent = resolvedCoverPalette?.accentColor(for: scheme) ?? Palette.accent

            HStack(alignment: .center, spacing: 18) {
                if showDetailSleeve {
                    Button {
                        showMeetingCoverPopover.toggle()
                    } label: {
                        FramelessAlbumSleeve(
                            image: resolvedCoverImage,
                            palette: resolvedCoverPalette,
                            fallbackColors: meetingFallbackColors,
                            thirdFallbackColor: meetingFallbackTriad.2,
                            size: 92,
                            cornerRadius: 10,
                            glowStyle: .heroMedium,
                            isGenerating: isGeneratingThisCover,
                            showHoverRegenerate: store.imageModelAvailable && previewCoverURL == nil,
                            imageRevision: activeMeetingCoverRevision,
                            onRegenerate: {
                                Task { await loadOrGenerateMeetingCover(for: doc, force: true) }
                            }
                        )
                    }
                    .buttonStyle(.plain)
                    .help("Click to inspect or save cover art")
                    .accessibilityLabel("Meeting cover art for \(doc.title)")
                    .popover(isPresented: $showMeetingCoverPopover, arrowEdge: .bottom) {
                        CoverArtPopover(
                            image: resolvedCoverImage,
                            fallbackColors: meetingFallbackColors,
                            captionLine: resolvedCoverCaption
                                ?? doc.title,
                            accentColor: coverAccent,
                            suggestedSaveName: "yap-meeting-\(doc.id).png",
                            isRegenerating: isGeneratingThisCover,
                            canRegenerate: store.imageModelAvailable && previewCoverURL == nil,
                            onRegenerate: {
                                Task { await loadOrGenerateMeetingCover(for: doc, force: true) }
                            }
                        )
                    }
                }

                VStack(alignment: .leading, spacing: 0) {
                    if editingTitle {
                        HStack(spacing: 6) {
                            TextField("Meeting title", text: $draftTitle)
                                .textFieldStyle(.plain)
                                .font(.system(size: 20, weight: .semibold))
                                .focused($titleFieldFocused)
                                .onSubmit { commitTitleRename(docId: doc.id) }
                                .onExitCommand { editingTitle = false }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(Surface.control(scheme))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(coverAccent.opacity(0.6), lineWidth: 0.75)
                                )
                            Button("Save") { commitTitleRename(docId: doc.id) }
                                .buttonStyle(ChipButtonStyle(selected: true))
                            Button("Cancel") { editingTitle = false }
                                .buttonStyle(ChipButtonStyle(selected: false))
                        }
                    } else {
                        Button {
                            draftTitle = doc.title
                            editingTitle = true
                            titleFieldFocused = true
                        } label: {
                            HStack(spacing: 8) {
                                Text(doc.title)
                                    .font(.system(size: 22, weight: .semibold))
                                    .tracking(-0.44)
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.leading)
                                    .lineLimit(3)
                                    .fixedSize(horizontal: false, vertical: true)
                                Image(systemName: "pencil")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Click to rename meeting")
                    }

                    let stamp = MeetingFormatting.shortDateTime(doc.createdAt)
                    if let sharedBy = doc.sharedBy {
                        Label("Shared by \(sharedBy)", systemImage: "person.crop.circle.badge.checkmark").font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color.primary.opacity(0.74)).padding(.top, 7)
                    }
                    Text(
                        (stamp.isEmpty ? "" : "\(stamp) · ")
                            + "\(MeetingFormatting.clock(doc.metrics.durationSeconds)) · "
                            + "\(doc.speakers.count) \(doc.speakers.count == 1 ? "speaker" : "speakers") · "
                            + "\(doc.metrics.wordCount) words"
                    )
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(Color.primary.opacity(0.74))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 7)

                    // Speaker legend (matching exact multitrack lane colors) + mood readout
                    if !doc.speakers.isEmpty || !moodReadout.isEmpty {
                        // Fewer names, each in full, rather than four cut short.
                        ViewThatFits(in: .horizontal) {
                            ForEach([4, 3, 2, 1], id: \.self) { limit in
                                speakerLegend(doc, limit: limit, mood: moodReadout, palette: resolvedCoverPalette, accent: coverAccent)
                            }
                            speakerLegend(doc, limit: 1, mood: "", palette: resolvedCoverPalette, accent: coverAccent)
                        }
                        .padding(.top, 11)
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(.top, 6)
            .padding(.horizontal, 18)
            .padding(.bottom, 18)
            }
            .task(id: layoutKey) {
                guard transcriptCache.key != layoutKey else { return }
                let filter = selectedSpeakerFilter
                let result = await PageLoading.run {
                    Self.buildTranscriptLayout(doc: doc, query: query, speakerFilter: filter, key: layoutKey)
                }
                if !Task.isCancelled { transcriptCache = result }
            }
            .task(id: "\(doc.id)|\(doc.title)|\(store.config.meetingAlbumArtEnabled)") {
                await loadOrGenerateMeetingCover(for: doc, force: false)
            }

            if store.finalizingMeetingIds.contains(doc.id) {
                finalizingInlineBanner(docId: doc.id)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
                    .transition(.opacity)
            }

            if doc.collab != nil && !store.selectedMeetingRoomVoiceIDs.isEmpty {
                RoomVoiceIDSaveBanner(store: store, meetingId: doc.id)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }

            MeetingNewVoicesLine(
                store: store, meetingId: doc.id, endedAt: PageLoading.parseISO8601Date(doc.endedAt ?? doc.createdAt))
                .padding(.horizontal, 12)
                .padding(.bottom, 6)

            // Whiteboards, slides and photos the paired iPhone took for this meeting.
            let savedPhotos = store.meetingPhotos(for: doc.id)
            if !savedPhotos.isEmpty {
                MeetingSyncedPhotosBar(photos: savedPhotos, previewImages: store.meetingPhotoPreviewImages)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 10)
            }
            // Files dropped on this Mac, camera snaps and screen grabs attached to this meeting.
            MeetingLocalAttachmentsBar(
                attachments: store.attachments, meetingId: doc.id,
                meetingStart: PageLoading.parseISO8601Date(doc.createdAt))
            .padding(.horizontal, 18)
            .padding(.bottom, 10)

            // Only show Transcript/Notes switcher if Notes isn't already open side-by-side.
            if !sideBySideNotesActive {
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
            }

            if sideBySideNotesActive || detailPane == .transcript {
                let effectivePaletteForDeck = resolvedCover.palette
                // Native SwiftUI Multitrack Timeline with real audio RMS waveforms, interactive
                // playhead scrubbing, and per-speaker Solo (S) & rename/profile controls.
                MeetingMultitrackTimeline(
                    doc: doc,
                    audioPlayer: audioPlayer,
                    playhead: audioPlayer.clock,
                    store: store,
                    selectedSpeakerFilter: $selectedSpeakerFilter,
                    moments: MeetingStore.reviewMoments(moments: store.selectedMeetingMoments, notes: store.selectedMeetingNotes),
                    onSelectMoment: { moment in
                        store.meetingMomentJump = MeetingMomentJump(
                            meetingId: doc.id, timestampSeconds: moment.timestampSeconds, segmentId: moment.segmentId)
                    },
                    searchMatches: query.isEmpty ? nil : filteredSegments,
                    onSeekCommitted: { time in
                        revealTranscriptTurn(at: time, in: layout.timelineIndex)
                    },
                    colorForSpeaker: { spk, idx in
                        meetingDetailSpeakerColor(for: doc, speaker: spk, index: idx, palette: effectivePaletteForDeck)
                    },
                    onRenameSpeaker: { speakerId, label in
                        editingSpeakerId = speakerId
                        editingSpeakerName = label
                        highlightedSuggestionIndex = -1
                        speakerFieldFocused = true
                    },
                    onTagSpeakerAsMe: { speakerId in
                        editingSpeakerId = nil
                        highlightedSuggestionIndex = -1
                        store.onTagMeetingSpeakerAsMe?(doc.id, speakerId)
                    },
                    onOpenSpeakerProfile: { profile in
                        openSpeakerProfile(profile, returnToMeetingId: doc.id)
                    },
                    coverPalette: effectivePaletteForDeck,
                    accentOverride: effectivePaletteForDeck?.accentColor(for: scheme),
                    paletteBorderOverride: effectivePaletteForDeck?.hairlineColor(for: scheme),
                    showsTransport: deckLayout == .rail
                )
                .padding(.horizontal, 13)
                .padding(.bottom, 8)

                // Inline speaker rename + saved-speaker autocomplete dropdown when editing a speaker.
                if let editSpkId = editingSpeakerId {
                    let suggestions = SpeakerVoiceprintStore.suggestions(
                        matching: editingSpeakerName,
                        in: store.speakerProfiles,
                        limit: 6
                    )
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Image(systemName: "person.text.rectangle")
                                .font(.system(size: 11))
                                .foregroundStyle(Palette.accent)
                            TextField("Assign speaker name…", text: $editingSpeakerName)
                                .textFieldStyle(.plain)
                                .font(.system(size: 11.5))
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
                                            speakerId: editSpkId,
                                            overrideName: suggestions[highlightedSuggestionIndex].name)
                                    } else {
                                        commitSpeakerRename(docId: doc.id, speakerId: editSpkId)
                                    }
                                }
                                .onExitCommand {
                                    editingSpeakerId = nil
                                    highlightedSuggestionIndex = -1
                                }
                            let editingIsAlreadyYou = doc.speakers.first(where: { $0.id == editSpkId })?.isYou == true
                            if !editingIsAlreadyYou {
                                Button {
                                    editingSpeakerId = nil
                                    highlightedSuggestionIndex = -1
                                    store.onTagMeetingSpeakerAsMe?(doc.id, editSpkId)
                                } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: "person.fill")
                                            .font(.system(size: 9))
                                        Text("Me")
                                    }
                                }
                                .buttonStyle(ChipButtonStyle(selected: false))
                                .help("Tag as me (\(store.selfVoiceProfile?.name ?? store.config.resolvedCollabDisplayName)) and update my Voice ID")
                            }
                            Button("Save") {
                                commitSpeakerRename(docId: doc.id, speakerId: editSpkId)
                            }
                            .buttonStyle(ChipButtonStyle(selected: true))
                            Button {
                                editingSpeakerId = nil
                                highlightedSuggestionIndex = -1
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 18, height: 18)
                            }
                            .buttonStyle(.plain)
                            .help("Cancel")
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Surface.control(scheme))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(Palette.accent.opacity(0.65), lineWidth: 0.75)
                        )

                        speakerAutocompleteDropdown(
                            docId: doc.id,
                            speakerId: editSpkId,
                            suggestions: suggestions
                        )
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
                }

                // Search bar (⌘F focuses, Esc clears)
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    StablePlaceholderTextField(
                        placeholder: "Search transcript…",
                        text: $searchQuery,
                        font: .system(size: 12)
                    )
                    .focused($transcriptSearchFocused)
                    .onSubmit {
                        stepSearchMatch(forward: true, index: layout.timelineIndex)
                    }
                    .onExitCommand {
                        searchQuery = ""
                        transcriptSearchFocused = false
                    }
                    if !query.isEmpty && !filteredSegments.isEmpty {
                        searchMatchStepper(index: layout.timelineIndex)
                    } else if !query.isEmpty || selectedSpeakerFilter != nil {
                        Text("\(filteredSegments.count)/\(doc.segments.count)")
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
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
                    if AppleOfflineTranslator.isSupported { BilingualSubtitleToggle(store: store) }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Surface.control(scheme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(transcriptSearchFocused ? Palette.accent.opacity(0.65) : Surface.hairline(scheme), lineWidth: transcriptSearchFocused ? 0.9 : 0.5)
                )
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
                .background {
                    ZStack {
                        Button("Search Transcript") { transcriptSearchFocused = true }
                            .keyboardShortcut("f", modifiers: .command)
                        Button("Next Match") { stepSearchMatch(forward: true, index: layout.timelineIndex) }
                            .keyboardShortcut("g", modifiers: .command)
                            .disabled(query.isEmpty || filteredSegments.isEmpty)
                        Button("Previous Match") { stepSearchMatch(forward: false, index: layout.timelineIndex) }
                            .keyboardShortcut("g", modifiers: [.command, .shift])
                            .disabled(query.isEmpty || filteredSegments.isEmpty)
                    }
                    .opacity(0)
                    .accessibilityHidden(true)
                }

                Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)

                // Full-width scrollable transcript turns
                let visiblePauseEvents = (query.isEmpty && selectedSpeakerFilter == nil) ? doc.pauseEvents : []
                if layout.key != layoutKey {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if filteredSegments.isEmpty && visiblePauseEvents.isEmpty {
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
                    let displayBlocks = layout.displayBlocks
                    let blockIdForSegment = layout.blockIdForSegment
                    let speakerMetaById = speakerMetadata(doc: doc, palette: resolvedDetailPalette)

                    PlayheadClockObserver(clock: audioPlayer.clock) { currentTime in
                        let playbackActive = audioPlayer.isAvailable && (audioPlayer.isPlaying || currentTime > 0)
                        let activeSegmentIds: Set<String> = playbackActive
                            ? layout.timelineIndex.activeSegmentIDs(at: currentTime)
                            : []
                        let primaryActiveSegmentId = playbackActive
                            ? layout.timelineIndex.activeSegmentID(at: currentTime)
                            : nil

                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 6) {
                                    ForEach(displayBlocks) { block in
                                        switch block {
                                        case .single(let seg):
                                            let playingTurn = activeSegmentIds.contains(seg.id) || momentHighlightSegmentId == seg.id
                                            transcriptTurnRow(
                                                doc: doc, seg: seg,
                                                isPlayingTurn: playingTurn,
                                                activeWordTime: playingTurn ? currentTime : nil,
                                                speakerMetaById: speakerMetaById)
                                                .id(block.id)
                                        case .overlap(_, let group):
                                            overlapClusterCard(
                                                doc: doc,
                                                segments: group,
                                                activeSegmentIds: activeSegmentIds,
                                                momentHighlightSegmentId: momentHighlightSegmentId,
                                                activeWordTime: playbackActive ? currentTime : nil,
                                                speakerMetaById: speakerMetaById)
                                                .id(block.id)
                                        case .pause(let ev):
                                            pauseAuditRow(ev)
                                                .id(block.id)
                                        case .micSwitch(let mark):
                                            micSwitchRow(mark)
                                                .id(block.id)
                                        }
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 10)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .onChange(of: primaryActiveSegmentId) { _, newId in
                                guard audioPlayer.isPlaying, let newId else { return }
                                let target = blockIdForSegment[newId] ?? newId
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    proxy.scrollTo(target, anchor: .center)
                                }
                            }
                            .onChange(of: momentHighlightSegmentId) { _, newId in
                                guard let newId else { return }
                                let target = blockIdForSegment[newId] ?? newId
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    proxy.scrollTo(target, anchor: .center)
                                }
                            }
                            .onChange(of: transcriptScrollRequest) { _, request in
                                guard let request else { return }
                                let target = blockIdForSegment[request.segmentId] ?? request.segmentId
                                withAnimation(.easeInOut(duration: 0.22)) {
                                    proxy.scrollTo(target, anchor: .center)
                                }
                            }
                            .onAppear {
                                if let id = momentHighlightSegmentId { proxy.scrollTo(blockIdForSegment[id] ?? id, anchor: .center) }
                            }
                        }
                    }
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
                    placeholder: "Add notes"
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        }
        .overlay(alignment: .bottomTrailing) { MeetingAttachmentNotice(attachments: store.attachments) }
        .mediaViewer($deckLightboxPhoto, store: store, previews: store.meetingPhotoPreviewImages)
        .background(alignment: .top) {
            // When `sideBySideNotesActive` is true, `HomeView` hoists `AppleMusicCoverBackdrop`
            // onto the full-width outer container spanning both Meeting Detail and the Notes rail.
            if !sideBySideNotesActive {
                let showLivingFallbackBackdrop = isGeneratingThisCover && resolvedCover.image == nil && resolvedCover.palette == nil
                if store.config.meetingAlbumArtEnabled,
                   (resolvedCover.path != nil || resolvedCover.palette != nil || showLivingFallbackBackdrop)
                {
                    let fallbackTriad = CoverFallbackGradient.triad(forMeetingTitle: doc.title, id: doc.id)
                    AppleMusicCoverBackdrop(
                        image: resolvedCover.image,
                        imagePath: resolvedCover.path,
                        palette: resolvedCover.palette,
                        fallbackColors: showLivingFallbackBackdrop ? (fallbackTriad.0, fallbackTriad.2) : nil,
                        height: 300,
                        opacity: 0.62,
                        revision: activeMeetingCoverRevision
                    )
                }
            }
        }
    }

    // MARK: - Meeting Cover Art Direction & Speaker Lane Tinting

    nonisolated private static func meetingMoodReadout(for doc: MeetingTranscriptDocument) -> String {
        let emotions = doc.segments.compactMap(\.emotion).map { $0.lowercased() }.filter { !$0.isEmpty }
        guard !emotions.isEmpty else { return "" }
        var counts: [String: Int] = [:]
        for e in emotions {
            let mapped: String
            switch e {
            case "neutral": mapped = "calm"
            case "happy": mapped = "upbeat"
            case "angry": mapped = "intense"
            case "sad": mapped = "reflective"
            case "surprised": mapped = "curious"
            default: mapped = e
            }
            counts[mapped, default: 0] += 1
        }
        let sorted = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        let top = sorted.prefix(2).map(\.key)
        return top.joined(separator: " · ")
    }

    /// Resolves speaker lane color in Meeting Detail:
    /// - `You` ALWAYS stays `Palette.accent` (Yap orange).
    /// - Other speakers inherit the meeting cover's primary → secondary → accent (clamped to lightness 0.42–0.60,
    ///   rotating past any hue within 25° of Yap orange), unless the user explicitly saved a custom profile hex.
    private func meetingDetailSpeakerColor(
        for doc: MeetingTranscriptDocument,
        speaker: MeetingSpeaker,
        index: Int,
        palette: CoverColorPalette?
    ) -> Color {
        if speaker.isYou { return Palette.accent }
        let label = doc.resolvedLabel(for: speaker.id).trimmingCharacters(in: .whitespacesAndNewlines)
        if !label.isEmpty,
           let configured = store.speakerProfiles.first(where: { $0.name.caseInsensitiveCompare(label) == .orderedSame })?.colorHex,
           let custom = MeetingSpeakerPalette.color(fromHex: configured)
        {
            return custom
        }
        if let palette {
            let nonYouSlot = doc.speakers.prefix(index).filter { !$0.isYou }.count
            return palette.speakerLaneColor(slot: nonYouSlot, scheme: scheme)
        }
        return speakerColor(forLabel: label, fallbackIndex: index, isYou: false)
    }

    nonisolated private static func meetingCoverArtInput(for doc: MeetingTranscriptDocument) -> CoverArtInput {
        let iso = ISO8601DateFormatter()
        let created = iso.date(from: doc.createdAt) ?? Date()
        var moodCounts: [String: Double] = [:]
        for e in doc.segments.compactMap(\.emotion) {
            let k = e == "neutral" ? "calm" : (e == "happy" ? "upbeat" : (e == "angry" ? "intense" : (e == "sad" ? "reflective" : e.lowercased())))
            moodCounts[k, default: 0] += 1
        }
        if moodCounts.isEmpty {
            moodCounts = ["focused": 0.65, "calm": 0.35]
        } else {
            let sum = max(1.0, moodCounts.values.reduce(0, +))
            for k in moodCounts.keys { moodCounts[k] = (moodCounts[k] ?? 0) / sum }
        }
        let sampleTexts = doc.segments.prefix(6).map { String($0.text.prefix(80)) }.filter { !$0.isEmpty }
        let topics = ([doc.title] + sampleTexts.prefix(3))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return CoverArtInput(
            kind: .meeting,
            id: doc.id,
            title: doc.title,
            localTime: CoverArtInput.localTimeString(from: created),
            durationSeconds: doc.metrics.durationSeconds,
            speakers: doc.speakers.count,
            words: doc.metrics.wordCount,
            mood: moodCounts,
            topics: Array(topics.prefix(4)),
            recent: RecentCoverHistory.shared.recent()
        )
    }

    @MainActor
    private func syncOuterMeetingBackdrop(for meetingId: String) {
        guard store.config.meetingAlbumArtEnabled else {
            store.meetingDetailCoverId = nil
            store.meetingDetailCoverBackdrop = nil
            return
        }
        store.meetingDetailCoverId = meetingId
        if activeMeetingCoverPath != nil || activeMeetingCoverPalette != nil {
            store.meetingDetailCoverBackdrop = WindowCoverBackdrop(
                imagePath: activeMeetingCoverPath,
                palette: activeMeetingCoverPalette,
                height: 300,
                opacity: 0.62,
                revision: activeMeetingCoverRevision
            )
        } else {
            store.meetingDetailCoverBackdrop = nil
        }
    }

    @MainActor
    private func loadOrGenerateMeetingCover(for doc: MeetingTranscriptDocument, force: Bool) async {
        if activeMeetingCoverMeetingId != doc.id {
            showMeetingCoverPopover = false
            activeMeetingCoverMeetingId = doc.id
            activeMeetingCoverImage = nil
            activeMeetingCoverPath = nil
            activeMeetingCoverPalette = nil
            activeMeetingCoverCaption = ""
            syncOuterMeetingBackdrop(for: doc.id)
        }

        if let previewURL = store.previewMeetingCoverURL {
            let (asset, caption) = await PageLoading.run {
                (CoverAsset.load(previewURL), CoverImageMetadata.load(forImageAt: previewURL)?.line
                    ?? CoverArtDirector.fallbackBrief(for: Self.meetingCoverArtInput(for: doc)).line)
            }
            guard !Task.isCancelled, store.selectedMeetingDocument?.id == doc.id else { return }
            let img = asset?.image
            let pal = asset?.palette
            activeMeetingCoverMeetingId = doc.id
            activeMeetingCoverImage = img
            activeMeetingCoverPath = img != nil ? previewURL.standardizedFileURL.path : nil
            activeMeetingCoverPalette = pal
            activeMeetingCoverCaption = caption
            syncOuterMeetingBackdrop(for: doc.id)
            return
        }

        guard store.config.meetingAlbumArtEnabled else {
            clearActiveMeetingCoverState()
            return
        }

        let meetingDir = MeetingStore.sessionDirectory(id: doc.id)
        let coverURL = LocalImageGenerator.meetingCoverURL(meetingDirectory: meetingDir)

        let (asset, caption) = await PageLoading.run { () -> (CoverAsset?, String) in
            guard let asset = CoverAsset.load(coverURL) else { return (nil, "") }
            return (asset, CoverImageMetadata.load(forImageAt: coverURL)?.line
                ?? CoverArtDirector.fallbackBrief(for: Self.meetingCoverArtInput(for: doc)).line)
        }
        guard !Task.isCancelled, store.selectedMeetingDocument?.id == doc.id else { return }
        if let cached = asset?.image {
            let pal = asset?.palette
            if !force {
                withAnimation(.easeInOut(duration: 0.45)) {
                    activeMeetingCoverMeetingId = doc.id
                    activeMeetingCoverImage = cached
                    activeMeetingCoverPath = coverURL.standardizedFileURL.path
                    activeMeetingCoverPalette = pal
                    activeMeetingCoverCaption = caption
                    syncOuterMeetingBackdrop(for: doc.id)
                }
                return
            } else if activeMeetingCoverImage == nil {
                activeMeetingCoverMeetingId = doc.id
                activeMeetingCoverImage = cached
                activeMeetingCoverPath = coverURL.standardizedFileURL.path
                activeMeetingCoverPalette = pal
                activeMeetingCoverCaption = caption
                syncOuterMeetingBackdrop(for: doc.id)
            }
        }

        // Never trigger real GPU generation during off-screen preview renders.
        guard !doc.id.hasPrefix("preview-"),
              store.previewAudioState == nil,
              store.previewTimeline == nil,
              store.previewTranscriptSearch == nil
        else {
            return
        }

        let available = await PageLoading.run { LocalImageGenerator.isCached }
        guard !Task.isCancelled, store.selectedMeetingDocument?.id == doc.id else { return }
        guard available else {
            if !force {
                activeMeetingCoverMeetingId = doc.id
                activeMeetingCoverImage = nil
                activeMeetingCoverPath = nil
                activeMeetingCoverPalette = nil
                activeMeetingCoverCaption = ""
                syncOuterMeetingBackdrop(for: doc.id)
            }
            return
        }

        guard generatingCoverMeetingId != doc.id else { return }
        generatingCoverMeetingId = doc.id
        store.meetingDetailGeneratingCoverId = doc.id
        defer {
            if generatingCoverMeetingId == doc.id {
                generatingCoverMeetingId = nil
            }
            if store.meetingDetailGeneratingCoverId == doc.id {
                store.meetingDetailGeneratingCoverId = nil
            }
        }

        let input = await PageLoading.run { Self.meetingCoverArtInput(for: doc) }
        let brief = await CoverArtDirector.direct(input: input)
        guard !Task.isCancelled, store.selectedMeetingDocument?.id == doc.id else { return }

        let seed = force
            ? UInt64.random(in: 1...UInt64(UInt32.max))
            : Flux2PromptSanitizer.stableSeed(from: ["meeting", LocalImageGenerator.coverCacheVersion, doc.id, doc.title])

        do {
            let result = try await LocalImageGenerator.shared.generateCoverWithQA(
                brief: brief,
                destinationURL: coverURL,
                seed: seed,
                forceRegenerate: force,
                backgroundCover: !force,
                recordHistory: true
            )
            // Always bump the Meetings List row revision once `cover-v2.png` is committed to disk,
            // so returning via `< Meetings` immediately displays the newly generated/regenerated cover.
            listCoverPrefetcher.markCoverUpdated(meetingId: doc.id)
            guard !Task.isCancelled, store.selectedMeetingDocument?.id == doc.id else { return }
            let saved = await PageLoading.run { CoverAsset.load(coverURL) }
            guard !Task.isCancelled, store.selectedMeetingDocument?.id == doc.id else { return }
            let loadedImg = saved?.image ?? result.nsImage
            let loadedPalette = saved?.palette
            withAnimation(.easeInOut(duration: 0.6)) {
                activeMeetingCoverMeetingId = doc.id
                activeMeetingCoverImage = loadedImg
                activeMeetingCoverPath = coverURL.standardizedFileURL.path
                activeMeetingCoverPalette = loadedPalette
                activeMeetingCoverCaption = brief.line
                activeMeetingCoverRevision &+= 1
                syncOuterMeetingBackdrop(for: doc.id)
            }
        } catch {
            // Silently keep fallback gradient on deferral/busy; retries on next open or manual Regenerate.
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
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10.5, weight: .semibold))
                            .offset(y: -0.5)
                        Text("Meetings").font(.system(size: 11.5, weight: .medium)).onOneLine()
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(QuietButtonStyle())
                Spacer()
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Finalizing…")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Palette.accent)
                    if sideBySideNotesActive && !store.showsSavedMeetingNotesPane {
                        Button {
                            withAnimation(.snappy(duration: 0.22)) {
                                store.meetingNotesPaneOverride = true
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "note.text")
                                    .font(.system(size: 10.5, weight: .medium))
                                Text("Notes")
                            }
                        }
                        .buttonStyle(MatteButtonStyle())
                        .help("Add Notes")
                    }
                }
            }
            .padding(.leading, windowChrome?.leadingInset ?? 12)
            .padding(.trailing, 12)
            .frame(height: windowChrome?.barHeight)
            .padding(.top, windowChrome == nil ? 10 : 0)
            .padding(.bottom, windowChrome == nil ? 6 : 2)

            VStack(alignment: .leading, spacing: 2) {
                Text(rec.title)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                Text(
                    store.meetingStatusMessage
                        ?? (store.showsSavedMeetingNotesPane
                            ? "Diarizing speakers and refining transcript… Keep editing notes on the right."
                            : "Diarizing speakers and refining transcript…")
                )
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)

            Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)

            if store.selectedMeetingLiveSegments.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    ProgressView().controlSize(.regular)
                    Text("Preparing speaker-labeled transcript…")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        Text("Live preview")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.tertiary)
                        ForEach(store.selectedMeetingLiveSegments) { seg in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(seg.speakerLabel)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                    Text(MeetingFormatting.clock(seg.start))
                                        .font(.system(size: 10).monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                                Text(seg.text)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.primary.opacity(0.85))
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(14)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func interruptedCanvas(_ rec: MeetingSessionRecord) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button {
                    closeMeetingDetail()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10.5, weight: .semibold))
                            .offset(y: -0.5)
                        Text("Meetings").font(.system(size: 11.5, weight: .medium)).onOneLine()
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(QuietButtonStyle())
                Spacer()
            }
            .padding(.leading, windowChrome?.leadingInset ?? 12)
            .padding(.trailing, 12)
            .frame(height: windowChrome?.barHeight)
            .padding(.top, windowChrome == nil ? 8 : 0)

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
                HStack(spacing: 8) {
                    Button {
                        audioPlayer.reset()
                        store.onResumeMeeting?(rec.id)
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(Color(red: 0.90, green: 0.24, blue: 0.20))
                                .frame(width: 6.5, height: 6.5)
                            Text("Resume Recording")
                        }
                    }
                    .buttonStyle(MatteButtonStyle())
                    .disabled(store.isRecordingMeeting || store.isFinalizingMeeting)

                    Button("Recover & Transcribe Now") {
                        store.onRefinalizeMeeting?(rec.id)
                    }
                    .buttonStyle(MatteButtonStyle(prominent: true))
                    .disabled(store.isRecordingMeeting || store.isFinalizingMeeting)
                }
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
        MeetingLiveLevelMetersView(
            isMeetingPaused: store.isMeetingPaused,
            dualChannel: store.meetingActiveCaptureMode == .dualChannel,
            micLevel: store.meetingMicLevelProvider,
            sysLevel: store.meetingSystemLevelProvider
        )
    }

    private func meterPill(label: String, value: Float) -> some View {
        let clamped = CGFloat(min(1, max(0, value)))
        return HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.1))
                    if clamped > 0.015 {
                        Capsule().fill(Palette.accent)
                            .frame(width: max(3, geo.size.width * clamped))
                    }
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
                        .onOneLine()
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(store.meetingSetupMessage ?? "Pre-download models now so meetings finalize fast after Stop.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(store.meetingSetupMessage == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                        .fixedSize(horizontal: false, vertical: true)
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
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("Open Settings") {
                store.onOpenSystemSettings?("Privacy_AudioCapture")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            Button {
                dismissedAudioWarningSessionId = store.activeMeetingId
                store.meetingSystemAudioWarning = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .help("Dismiss")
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
                Text("Saved speakers")
                    .font(.system(size: 11, weight: .semibold))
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
                            .offset(y: -0.5)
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
                            .onOneLine()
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
                            .offset(y: -0.5)
                        Text(profileReturnMeetingId != nil ? "Back to Meeting" : "Meetings")
                            .onOneLine()
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(QuietButtonStyle())

                Spacer()

                Button {
                    showVoiceprintSync = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Sync with Nearby Yapper")
                    }
                }
                .buttonStyle(MatteButtonStyle())
                .help("Share speaker profiles with other Yappers nearby")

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

            YourVoiceIDCard(store: store)
                .padding(.horizontal, 14)
                .padding(.bottom, 9)

            if let notice = store.voiceprintSyncNotice {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Text(notice)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button {
                        store.voiceprintSyncNotice = nil
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                    }
                    .buttonStyle(QuietButtonStyle())
                    .accessibilityLabel("Dismiss")
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            }

            // Search bar
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                StablePlaceholderTextField(
                    placeholder: "Search speakers…",
                    text: $profileSearchQuery,
                    font: .system(size: 12)
                )
                .onExitCommand { profileSearchQuery = "" }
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
                                        if entry.isSelfProfile {
                                            statusPill("You", color: Palette.accent)
                                        }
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
                                if !entry.isSelfProfile {
                                    Button("Mark as me…") { prepareSelfAssignment(entry) }
                                        .disabled(!store.canAssignSelfProfile)
                                }
                                if entry.hasVoiceprint {
                                    Button("Reset Voice Signatures…") {
                                        pendingResetVoiceprint = entry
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

    private func prepareSelfAssignment(_ entry: SpeakerVoiceprintStore.Entry) {
        do {
            pendingSelfAssignment = try .init(source: entry, profiles: store.speakerProfiles)
        } catch {
            assignmentNotice = error.localizedDescription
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
                || SpeakerVoiceprintStore.normalizedHex(profileDraftColorHex) != existing.colorHex
        }()

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    if isDirty {
                        confirmUnsavedProfileExit = true
                    } else {
                        exitSpeakerProfileEditor()
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10.5, weight: .semibold))
                            .offset(y: -0.5)
                        Text(profileReturnMeetingId != nil ? "Back to Meeting" : "People")
                            .onOneLine()
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(QuietButtonStyle())

                Spacer()

                if profileSavedFlash {
                    Label("Saved", systemImage: "checkmark")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.green)
                        .transition(.opacity)
                }

                if let existing {
                    Menu {
                        if profileReturnMeetingId != nil {
                            Button("All Speakers") {
                                selectedProfileName = nil
                                isCreatingNewProfile = false
                            }
                        }
                        if existing.hasVoiceprint {
                            Button("Reset All Voice Signatures…") {
                                pendingResetVoiceprint = existing
                            }
                        }
                        Divider()
                        Button("Delete Profile…", role: .destructive) {
                            pendingDeleteProfileName = existing.name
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

                Button(isCreatingNewProfile ? "Add Speaker" : "Save Changes") {
                    saveCurrentSpeakerProfile()
                }
                .buttonStyle(MatteButtonStyle(prominent: true))
                .keyboardShortcut("s", modifiers: .command)
                .disabled(trimmedDraft.isEmpty || !isDirty)
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 8)
            .animation(.easeOut(duration: 0.16), value: profileSavedFlash)

            Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Header avatar + name
                    HStack(spacing: 10) {
                        speakerAvatarBadge(
                            name: trimmedDraft.isEmpty ? "?" : trimmedDraft,
                            size: 36,
                            colorOverride: profileDraftColorHex.flatMap { Self.color(fromHex: $0) }
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(isCreatingNewProfile ? "New Speaker Profile" : (existing?.name ?? trimmedDraft))
                                .font(.system(size: 14.5, weight: .semibold))
                            if let existing {
                                Text(existing.hasVoiceprint
                                    ? "Voiceprint active · \(existing.sampleCount) \(existing.sampleCount == 1 ? "voice signature" : "voice signatures")"
                                    : "No voice signature enrolled yet")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let existing {
                            Spacer(minLength: 4)
                            if existing.isSelfProfile {
                                statusPill("You", color: Palette.accent)
                            } else {
                                Button("Mark as me…") { prepareSelfAssignment(existing) }
                                    .buttonStyle(MatteButtonStyle())
                                    .fixedSize()
                                    .disabled(isDirty || !store.canAssignSelfProfile)
                                    .help(isDirty ? "Save your edits first" : "Use this speaker’s saved samples for your Voice ID")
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
                                .focused($profileNameFocused)
                                .onSubmit {
                                    if !trimmedDraft.isEmpty && isDirty {
                                        saveCurrentSpeakerProfile()
                                    }
                                }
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

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Indicator Color")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if profileDraftColorHex != nil {
                                    Button("Reset to Auto") {
                                        profileDraftColorHex = nil
                                    }
                                    .buttonStyle(.plain)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                                }
                            }
                            speakerColorPickerRow(name: trimmedDraft.isEmpty ? (existing?.name ?? "") : trimmedDraft)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Role / Company (optional)")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            TextField("e.g. Product Designer · Acme", text: $profileDraftRole)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5))
                                .onSubmit {
                                    if !trimmedDraft.isEmpty && isDirty {
                                        saveCurrentSpeakerProfile()
                                    }
                                }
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
                                .frame(height: 64)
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

                    // Multi-sample Voice Signatures card
                    if let existing {
                        voiceSignaturesCard(for: existing)
                    }

                    // Meetings featuring this speaker
                    if !isCreatingNewProfile && !profileMeetings.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Meetings (\(profileMeetings.count))")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                            ForEach(profileMeetings) { session in
                                let stamp = MeetingFormatting.shortDateTime(session.createdAt)
                                Button {
                                    store.showingSpeakerProfiles = false
                                    selectedProfileName = nil
                                    isCreatingNewProfile = false
                                    profileReturnMeetingId = nil
                                    openMeeting(session.id)
                                } label: {
                                    HStack(spacing: 8) {
                                        VStack(alignment: .leading, spacing: 1.5) {
                                            Text(session.title)
                                                .font(.system(size: 12, weight: .semibold))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text(
                                                (stamp.isEmpty ? "" : "\(stamp) · ")
                                                    + "\(MeetingFormatting.clock(session.durationSeconds)) · \(session.wordCount) words"
                                            )
                                            .font(.system(size: 10.5).monospacedDigit())
                                            .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        if session.isCollaborative {
                                            HStack(spacing: 4) {
                                                Circle()
                                                    .fill(Palette.accent)
                                                    .frame(width: 5, height: 5)
                                                Text(session.collabParticipantCount > 1
                                                    ? "\(session.collabParticipantCount) Yappers"
                                                    : "Room")
                                                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                            }
                                            .padding(.horizontal, 6.5)
                                            .padding(.vertical, 2.5)
                                            .background(Capsule().fill(Surface.card(scheme)))
                                            .overlay(Capsule().strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
                                        }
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

    private func voiceSignaturesCard(for entry: SpeakerVoiceprintStore.Entry) -> some View {
        let cardShape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: entry.hasVoiceprint ? "waveform.badge.checkmark" : "waveform")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(entry.hasVoiceprint ? .green : .secondary)
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(entry.hasVoiceprint
                        ? "Voice Signatures (\(entry.samples.count))"
                        : "Voice Signatures")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Associate multiple mics, rooms, or meeting clips to recognize \(entry.name) reliably.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
            }

            // Action row: Record live sample + Add from existing meeting
            HStack(spacing: 6) {
                Button {
                    store.onToggleRecordVoiceSample?(entry.name)
                } label: {
                    HStack(spacing: 5) {
                        if store.isRecordingVoiceSample {
                            Circle().fill(Color.red).frame(width: 6.5, height: 6.5)
                            Text("Stop & Save Sample")
                        } else if store.isProcessingVoiceSample {
                            ProgressView().controlSize(.mini)
                            Text("Extracting…")
                        } else {
                            Image(systemName: "mic.badge.plus")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text("Record Sample")
                        }
                    }
                }
                .buttonStyle(ChipButtonStyle(selected: store.isRecordingVoiceSample))
                .disabled(store.isProcessingVoiceSample)
                .help("Record a 3–8 second microphone clip to add as a voice signature for \(entry.name)")

                Button {
                    showAddSampleFromMeeting.toggle()
                    if showAddSampleFromMeeting {
                        store.availableSpeakerEmbeddingCandidates { cands in
                            sampleCandidates = cands
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus.circle")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("Add from Meeting")
                    }
                }
                .buttonStyle(ChipButtonStyle(selected: showAddSampleFromMeeting))
                .help("Attach another speaker’s voice signature from a saved meeting to \(entry.name)")

                Spacer(minLength: 4)
            }

            if let msg = store.voiceSampleStatusMessage, !msg.isEmpty {
                HStack(spacing: 6) {
                    if store.isRecordingVoiceSample || store.isProcessingVoiceSample {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "info.circle")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.orange)
                    }
                    Text(msg)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Surface.wash(scheme)))
            }

            // Inline picker of saved meeting speakers with embeddings
            if showAddSampleFromMeeting {
                let existingPairs = Set(entry.samples.compactMap { s -> String? in
                    guard let mid = s.meetingId, let sid = s.speakerId else { return nil }
                    return "\(mid)::\(sid)"
                })
                let available = sampleCandidates.filter { !existingPairs.contains($0.id) }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Pick a speaker from a saved meeting")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Toggle("Also rename in meeting", isOn: $renameCandidateInMeeting)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }

                    if available.isEmpty {
                        Text("No additional speaker voice samples available in saved meetings yet.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 4)
                    } else {
                        VStack(spacing: 3) {
                            ForEach(available.prefix(8)) { cand in
                                Button {
                                    store.onAttachMeetingSpeakerSample?(entry.name, cand, renameCandidateInMeeting)
                                    sampleCandidates.removeAll { $0.id == cand.id }
                                    store.meetingsForSpeaker(named: entry.name) { records in
                                        self.profileMeetings = records
                                    }
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "plus.circle.fill")
                                            .font(.system(size: 11))
                                            .foregroundStyle(Palette.accent)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text("\(cand.speakerLabel) · \(cand.meetingTitle)")
                                                .font(.system(size: 11, weight: .medium))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text("\(MeetingFormatting.shortDateTime(cand.createdAt)) · \(MeetingFormatting.clock(cand.speakingSeconds)) spoken")
                                                .font(.system(size: 9.5).monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(Surface.card(scheme))
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Surface.wash(scheme)))
            }

            // Enrolled individual voice signature samples list
            if !entry.samples.isEmpty {
                VStack(spacing: 4) {
                    ForEach(entry.samples) { sample in
                        HStack(spacing: 7) {
                            Image(systemName: "waveform")
                                .font(.system(size: 10))
                                .foregroundStyle(.green)
                            Text(sample.label)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if !sample.createdAt.isEmpty {
                                Text(MeetingFormatting.shortDateTime(sample.createdAt))
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.tertiary)
                            }
                            Button {
                                store.onRemoveSpeakerVoiceSample?(entry.name, sample.id)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 18, height: 18)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Remove this voice sample")
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Surface.card(scheme))
                        )
                    }
                }
            }
        }
        .padding(10)
        .background(cardShape.fill(Surface.control(scheme)))
        .overlay(cardShape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
    }

    private func speakerAvatarBadge(name: String, size: CGFloat, colorOverride: Color? = nil) -> some View {
        let parts = name.split(whereSeparator: \.isWhitespace)
        let initials: String = {
            if parts.count >= 2 {
                return "\(parts[0].prefix(1))\(parts[1].prefix(1))".uppercased()
            }
            return String(name.prefix(2)).uppercased()
        }()
        let color = colorOverride ?? speakerColor(forLabel: name, fallbackIndex: 0, isYou: false)
        return ZStack {
            Circle().fill(color.opacity(scheme == .dark ? 0.28 : 0.18))
            Text(initials.isEmpty ? "?" : initials)
                .font(.system(size: size * 0.40, weight: .bold))
                .foregroundStyle(color)
        }
        .frame(width: size, height: size)
    }

    private func speakerColorPickerRow(name: String) -> some View {
        let resolvedCustom = profileDraftColorHex.flatMap { Self.color(fromHex: $0) }
            ?? speakerColor(forLabel: name, fallbackIndex: 0, isYou: false)
        let customColorBinding = Binding<Color>(
            get: { resolvedCustom },
            set: { newColor in
                if let hex = Self.hexString(from: newColor) {
                    profileDraftColorHex = hex
                }
            }
        )
        return HStack(spacing: 6) {
            ForEach(SpeakerVoiceprintStore.presetColorHexes, id: \.self) { hex in
                let swatch = Self.color(fromHex: hex) ?? Palette.accent
                let isSelected = SpeakerVoiceprintStore.normalizedHex(profileDraftColorHex) == hex
                Button {
                    profileDraftColorHex = hex
                } label: {
                    ZStack {
                        Circle()
                            .fill(swatch)
                            .frame(width: 18, height: 18)
                        if isSelected {
                            Circle()
                                .strokeBorder(Color.white.opacity(0.95), lineWidth: 2)
                                .frame(width: 18, height: 18)
                            Circle()
                                .strokeBorder(swatch, lineWidth: 1.5)
                                .frame(width: 22, height: 22)
                        }
                    }
                    .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("Set speaker color \(hex)")
            }

            Rectangle()
                .fill(Surface.hairline(scheme))
                .frame(width: 0.5, height: 16)
                .padding(.horizontal, 2)

            ColorPicker("", selection: customColorBinding, supportsOpacity: false)
                .labelsHidden()
                .frame(width: 24, height: 22)
                .help("Pick any custom color")

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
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

    static func color(fromHex hex: String) -> Color? {
        guard let norm = SpeakerVoiceprintStore.normalizedHex(hex) else { return nil }
        let digits = String(norm.dropFirst())
        guard let value = UInt32(digits, radix: 16) else { return nil }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }

    static func hexString(from color: Color) -> String? {
        let nsColor = NSColor(color)
        guard let srgb = nsColor.usingColorSpace(.sRGB) else { return nil }
        let r = Int((max(0, min(1, srgb.redComponent)) * 255.0).rounded())
        let g = Int((max(0, min(1, srgb.greenComponent)) * 255.0).rounded())
        let b = Int((max(0, min(1, srgb.blueComponent)) * 255.0).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    private func openSpeakerProfilesList(returnToMeetingId: String?) {
        // From a meeting the list stays beside it. From anywhere else it is a page of its own.
        guard returnToMeetingId != nil else { return store.openPeople() }
        editingSpeakerId = nil
        highlightedSuggestionIndex = -1
        profileReturnMeetingId = returnToMeetingId
        selectedProfileName = nil
        isCreatingNewProfile = false
        showAddSampleFromMeeting = false
        profileSearchQuery = ""
        store.voiceSampleStatusMessage = nil
        store.showingSpeakerProfiles = true
        store.reloadMeetings()
    }

    private func openSpeakerProfile(_ entry: SpeakerVoiceprintStore.Entry, returnToMeetingId: String?) {
        editingSpeakerId = nil
        highlightedSuggestionIndex = -1
        profileReturnMeetingId = returnToMeetingId
        selectedProfileName = entry.name
        isCreatingNewProfile = false
        showAddSampleFromMeeting = false
        profileDraftName = entry.name
        profileDraftRole = entry.role ?? ""
        profileDraftNotes = entry.notes ?? ""
        profileDraftColorHex = entry.colorHex
        profileMeetings = []
        store.voiceSampleStatusMessage = nil
        store.showingSpeakerProfiles = true
        store.meetingsForSpeaker(named: entry.name) { records in
            if self.selectedProfileName?.caseInsensitiveCompare(entry.name) == .orderedSame {
                self.profileMeetings = records
            }
        }
    }

    private func openNewSpeakerProfile() {
        selectedProfileName = nil
        isCreatingNewProfile = true
        showAddSampleFromMeeting = false
        profileDraftName = ""
        profileDraftRole = ""
        profileDraftNotes = ""
        profileDraftColorHex = nil
        profileMeetings = []
        store.voiceSampleStatusMessage = nil
        profileNameFocused = true
    }

    private func exitSpeakerProfileEditor() {
        showAddSampleFromMeeting = false
        store.voiceSampleStatusMessage = nil
        if profileReturnMeetingId != nil {
            closeSpeakerProfiles()
        } else {
            closeSpeakerProfiles()
            store.openPeople()
        }
    }

    /// People & Voices asked for somebody's details.
    private func takeSpeakerEditor() {
        guard !libraryOnly, let name = store.speakerEditorName else { return }
        store.speakerEditorName = nil
        guard let entry = store.speakerProfiles.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { return }
        openSpeakerProfile(entry, returnToMeetingId: nil)
    }

    private func closeSpeakerProfiles() {
        store.showingSpeakerProfiles = false
        selectedProfileName = nil
        isCreatingNewProfile = false
        showAddSampleFromMeeting = false
        store.voiceSampleStatusMessage = nil
        if let returnId = profileReturnMeetingId {
            profileReturnMeetingId = nil
            store.selectMeeting(id: returnId)
        }
    }

    private func saveCurrentSpeakerProfile() {
        let newName = profileDraftName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty else { return }
        let oldName = isCreatingNewProfile ? nil : selectedProfileName
        store.onSaveSpeakerProfile?(oldName, newName, profileDraftRole, profileDraftNotes, profileDraftColorHex)
        selectedProfileName = newName
        isCreatingNewProfile = false
        profileSavedFlash = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            profileSavedFlash = false
        }
        store.meetingsForSpeaker(named: newName) { records in
            self.profileMeetings = records
        }
    }

    private func statusPill(_ title: String, color: Color) -> some View {
        Text(title)
            .onOneLine()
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

    /// Consistent speaker colour keyed by configured speaker profile color first, then resolved
    /// person name (falling back to slot index for generic `"Speaker N"` labels) so a speaker
    /// keeps the same colour across chips, multitrack lanes, turns, and profile.
    private func speakerColor(forLabel label: String, fallbackIndex: Int, isYou: Bool) -> Color {
        MeetingSpeakerPalette.color(
            forLabel: label, fallbackIndex: fallbackIndex, isYou: isYou, profiles: store.speakerProfiles)
    }

    private func startMeeting() {
        audioPlayer.stop()
        let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        store.onStartMeeting?(title.isEmpty ? nil : title)
        newTitle = ""
        livePane = .transcript
    }

    private func clearActiveMeetingCoverState() {
        activeMeetingCoverMeetingId = nil
        activeMeetingCoverImage = nil
        activeMeetingCoverPath = nil
        activeMeetingCoverPalette = nil
        activeMeetingCoverCaption = ""
        showMeetingCoverPopover = false
        store.meetingDetailCoverId = nil
        store.meetingDetailCoverBackdrop = nil
        store.meetingDetailGeneratingCoverId = nil
    }

    private func openMeeting(_ id: String, initialSearchQuery: String = "") {
        audioPlayer.stop()
        clearActiveMeetingCoverState()
        selectedSpeakerFilter = nil
        searchQuery = initialSearchQuery
        searchCursorTime = 0
        editingSpeakerId = nil
        editingTitle = false
        detailPane = .transcript
        store.selectMeeting(id: id)
    }

    private func closeMeetingDetail() {
        audioPlayer.stop()
        clearActiveMeetingCoverState()
        selectedSpeakerFilter = nil
        searchQuery = ""
        searchCursorTime = 0
        editingSpeakerId = nil
        editingTitle = false
        store.selectMeeting(id: nil)
    }

    private enum TranscriptDisplayBlock: Identifiable {
        case single(MeetingSegment)
        case overlap(id: String, segments: [MeetingSegment])
        case pause(MeetingPauseEvent)
        case micSwitch(MicSwitchMark)

        var id: String {
            switch self {
            case .single(let seg): return seg.id
            case .overlap(let id, _): return id
            case .pause(let ev): return "pause-\(ev.id)"
            case .micSwitch(let mark): return mark.id
            }
        }

        var sortTime: Double {
            switch self {
            case .single(let seg): return seg.start
            case .overlap(_, let segs): return segs.first?.start ?? 0
            case .pause(let ev): return ev.pausedAtSessionSeconds
            case .micSwitch(let mark): return mark.atSessionSeconds
            }
        }
    }

    /// Groups consecutive turns from distinct speakers that genuinely overlap in time into a single
    /// simultaneous-speech cluster (capped in span/size so lively meetings never collapse into one card),
    /// and interleaves any pause/resume audit markers chronologically.
    nonisolated private static func groupTranscriptBlocks(
        _ segments: [MeetingSegment],
        pauseEvents: [MeetingPauseEvent] = [],
        micSwitches: [MicSwitchMark] = []
    ) -> [TranscriptDisplayBlock] {
        var blocks: [TranscriptDisplayBlock] = []
        var i = 0
        while i < segments.count {
            let anchorStart = segments[i].start
            var cluster = [segments[i]]
            var clusterEnd = segments[i].end
            var j = i + 1
            while j < segments.count
                && cluster.count < 6
                && segments[j].start < clusterEnd - 0.08
                && (segments[j].end - anchorStart) <= 18.0
            {
                cluster.append(segments[j])
                clusterEnd = max(clusterEnd, segments[j].end)
                j += 1
            }
            let distinctSpeakers = Set(cluster.map(\.speakerId))
            if cluster.count >= 2 && distinctSpeakers.count >= 2 {
                blocks.append(.overlap(id: "ov-" + cluster[0].id, segments: cluster))
            } else {
                for seg in cluster {
                    blocks.append(.single(seg))
                }
            }
            i = j
        }
        guard !pauseEvents.isEmpty || !micSwitches.isEmpty else { return blocks }
        var combined: [(time: Double, order: Int, block: TranscriptDisplayBlock)] = blocks.enumerated().map {
            ($1.sortTime, $0 * 2, $1)
        }
        for (idx, ev) in pauseEvents.enumerated() {
            combined.append((ev.pausedAtSessionSeconds, idx * 2 + 1, .pause(ev)))
        }
        for (idx, mark) in micSwitches.enumerated() {
            combined.append((mark.atSessionSeconds, idx * 2 + 1, .micSwitch(mark)))
        }
        combined.sort {
            if abs($0.time - $1.time) > 1e-4 { return $0.time < $1.time }
            return $0.order < $1.order
        }
        return combined.map(\.block)
    }

    /// One small line, no button and nothing to dismiss.
    private func micSwitchRow(_ mark: MicSwitchMark) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "mic")
                .font(.system(size: 8.5, weight: .medium))
            Text("\(MeetingFormatting.clock(mark.atSessionSeconds)) · \(mark.microphone)")
                .font(.system(size: 9.5).monospacedDigit())
                .lineLimit(1)
        }
        .foregroundStyle(.tertiary)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Switched to \(mark.microphone) at \(MeetingFormatting.clock(mark.atSessionSeconds))")
        .help("Yap moved to this microphone in a pause because it hears you better")
    }

    private func pauseAuditRow(_ ev: MeetingPauseEvent) -> some View {
        let startClock = MeetingFormatting.clock(ev.pausedAtSessionSeconds)
        let pausedWall = MeetingFormatting.shortTime(ev.pausedAt)
        let summaryText: String
        let tooltipText: String
        if let endSec = ev.resumedAtSessionSeconds, let resumedBy = ev.resumedBy {
            let endClock = MeetingFormatting.clock(endSec)
            let resumedWall = ev.resumedAt.map(MeetingFormatting.shortTime) ?? ""
            summaryText = "Paused by \(ev.pausedBy) at \(startClock) · Resumed by \(resumedBy) at \(endClock)"
            var tipParts = ["Paused by \(ev.pausedBy) at \(startClock)" + (pausedWall.isEmpty ? "" : " (\(pausedWall))")]
            tipParts.append("Resumed by \(resumedBy) at \(endClock)" + (resumedWall.isEmpty ? "" : " (\(resumedWall))"))
            if let dur = ev.durationSeconds, dur >= 1 {
                tipParts.append("Duration \(MeetingFormatting.clock(dur))")
            }
            tooltipText = tipParts.joined(separator: " · ")
        } else {
            summaryText = "Paused by \(ev.pausedBy) at \(startClock) · Ended while paused"
            tooltipText = "Paused by \(ev.pausedBy) at \(startClock)" + (pausedWall.isEmpty ? "" : " (\(pausedWall))")
        }

        return HStack(spacing: 8) {
            Rectangle()
                .fill(Surface.faintHairline(scheme))
                .frame(height: 0.5)
            HStack(spacing: 5) {
                Image(systemName: "pause.circle")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Palette.accent.opacity(0.85))
                Text(summaryText)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 3.5)
            .background(Capsule().fill(Surface.control(scheme)))
            .overlay(Capsule().strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
            .help(tooltipText)
            Rectangle()
                .fill(Surface.faintHairline(scheme))
                .frame(height: 0.5)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
    }

    private func speakerMetadata(doc: MeetingTranscriptDocument, palette: CoverColorPalette?) -> [String: TranscriptSpeakerMeta] {
        var metaById: [String: TranscriptSpeakerMeta] = [:]
        metaById.reserveCapacity(doc.speakers.count)
        for (idx, spk) in doc.speakers.enumerated() {
            let label = doc.resolvedLabel(for: spk.id)
            let isUnnamed = !spk.isYou && MeetingSpeaker.isUnnamedLabel(label)
            let color = meetingDetailSpeakerColor(for: doc, speaker: spk, index: idx, palette: palette)
            let profile = store.speakerProfiles.first {
                $0.name.caseInsensitiveCompare(label) == .orderedSame
            }
            let unsure: AmbientSpeakerInfo? = spk.isYou ? nil : doc.activeSuggestion(for: spk.id).map { guess in
                AmbientSpeakerInfo(
                    id: spk.id, name: label, isUnnamed: false, isYou: false,
                    seconds: spk.totalSpeakingSeconds, index: idx,
                    hasEmbedding: !(spk.embedding ?? []).isEmpty,
                    suggestion: guess, placeholderLabel: doc.placeholderLabel(for: spk.id))
            }
            metaById[spk.id] = TranscriptSpeakerMeta(
                index: idx, isYou: spk.isYou, label: label,
                isUnnamed: isUnnamed, color: color, profile: profile, unsure: unsure
            )
        }

        return metaById
    }

    nonisolated private static func buildTranscriptLayout(
        doc: MeetingTranscriptDocument, query: String, speakerFilter: String?, key: String
    ) -> TranscriptLayoutCache {
        let filteredSegments = doc.segments.filter { seg in
            if let spk = speakerFilter, seg.speakerId != spk { return false }
            if !query.isEmpty {
                let label = doc.resolvedLabel(for: seg.speakerId)
                return seg.text.localizedCaseInsensitiveContains(query)
                    || label.localizedCaseInsensitiveContains(query)
            }
            return true
        }
        let visiblePauseEvents = (query.isEmpty && speakerFilter == nil) ? doc.pauseEvents : []
        let visibleMicSwitches = (query.isEmpty && speakerFilter == nil) ? doc.micSwitches ?? [] : []
        let displayBlocks = Self.groupTranscriptBlocks(
            filteredSegments, pauseEvents: visiblePauseEvents, micSwitches: visibleMicSwitches)
        var blockIdForSegment: [String: String] = [:]
        blockIdForSegment.reserveCapacity(filteredSegments.count)
        for block in displayBlocks {
            switch block {
            case .single(let seg): blockIdForSegment[seg.id] = block.id
            case .overlap(let id, let group):
                for seg in group { blockIdForSegment[seg.id] = id }
            case .pause, .micSwitch:
                break
            }
        }
        return TranscriptLayoutCache(
            key: key,
            moodReadout: meetingMoodReadout(for: doc),
            filteredSegments: filteredSegments,
            displayBlocks: displayBlocks,
            blockIdForSegment: blockIdForSegment,
            timelineIndex: MeetingTimelineIndex(filteredSegments)
        )
    }

    private func overlapClusterCard(
        doc: MeetingTranscriptDocument,
        segments: [MeetingSegment],
        activeSegmentIds: Set<String>,
        momentHighlightSegmentId: String?,
        activeWordTime: Double?,
        speakerMetaById: [String: TranscriptSpeakerMeta]
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let spanStart = segments.map(\.start).min() ?? 0
        let spanEnd = segments.map(\.end).max() ?? spanStart
        var seenSpeakers: [String] = []
        for s in segments where !seenSpeakers.contains(s.speakerId) {
            seenSpeakers.append(s.speakerId)
        }
        let anyPlaying = segments.contains { activeSegmentIds.contains($0.id) || $0.id == momentHighlightSegmentId }

        return HStack(spacing: 0) {
            Rectangle()
                .fill(anyPlaying ? Palette.accent.opacity(0.85) : Palette.accent.opacity(0.42))
                .frame(width: 2.5)

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "person.2.wave.2")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Palette.accent.opacity(0.85))
                    Text("Overlapping")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text("\(MeetingFormatting.clock(spanStart))–\(MeetingFormatting.clock(spanEnd))")
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer(minLength: 6)
                    HStack(spacing: 6) {
                        ForEach(seenSpeakers, id: \.self) { spkId in
                            let meta = speakerMetaById[spkId]
                            let label = meta?.label ?? doc.resolvedLabel(for: spkId)
                            let color = meta?.color ?? speakerColor(forLabel: label, fallbackIndex: 0, isYou: false)
                            HStack(spacing: 3.5) {
                                Circle().fill(color).frame(width: 5, height: 5)
                                Text(label)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Surface.control(scheme).opacity(0.55))

                Rectangle()
                    .fill(Surface.faintHairline(scheme))
                    .frame(height: 0.5)

                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(segments.enumerated()), id: \.element.id) { idx, seg in
                        if idx > 0 {
                            Rectangle()
                                .fill(Surface.faintHairline(scheme))
                                .frame(height: 0.5)
                                .padding(.leading, 14)
                        }
                        let playingTurn = activeSegmentIds.contains(seg.id) || momentHighlightSegmentId == seg.id
                        transcriptTurnRow(
                            doc: doc,
                            seg: seg,
                            isPlayingTurn: playingTurn,
                            activeWordTime: playingTurn ? activeWordTime : nil,
                            speakerMetaById: speakerMetaById,
                            insideOverlapGroup: true
                        )
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .background(shape.fill(Surface.card(scheme)))
        .clipShape(shape)
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func transcriptTurnRow(
        doc: MeetingTranscriptDocument,
        seg: MeetingSegment,
        isPlayingTurn: Bool,
        activeWordTime: Double?,
        speakerMetaById: [String: TranscriptSpeakerMeta],
        insideOverlapGroup: Bool = false
    ) -> some View {
        let meta = speakerMetaById[seg.speakerId]
        let isYou = meta?.isYou ?? false
        let spkLabel = meta?.label ?? doc.resolvedLabel(for: seg.speakerId)
        let isUnnamed = meta?.isUnnamed ?? (!isYou && MeetingSpeaker.isUnnamedLabel(spkLabel))
        let color = meta?.color ?? speakerColor(forLabel: spkLabel, fallbackIndex: 0, isYou: isYou)
        let segProfile = meta?.profile

        if seg.isPeerMuted {
            let trimmed = seg.speakerLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            let peerName = trimmed.isEmpty ? spkLabel : trimmed
            AmbientPeerMutedRow(
                timeLabel: MeetingFormatting.clock(seg.start),
                peerName: peerName,
                durationSeconds: max(1, seg.end - seg.start),
                ambientLayout: false
            )
        } else {
            TranscriptTurnRowContainer(
            seg: seg,
            spkLabel: spkLabel,
            isYou: isYou,
            isUnnamed: isUnnamed,
            color: color,
            isPlayingTurn: isPlayingTurn,
            isAudioPlaying: audioPlayer.isPlaying,
            isAudioAvailable: audioPlayer.isAvailable,
            isFilteredToSpeaker: selectedSpeakerFilter == seg.speakerId,
            insideOverlapGroup: insideOverlapGroup,
            collabDisplayName: store.selfVoiceProfile?.name ?? store.config.resolvedCollabDisplayName,
            segProfile: segProfile,
            unsure: meta?.unsure,
            directory: MeetingStore.sessionDirectory(id: doc.id),
            profiles: store.speakerProfiles,
            scheme: scheme,
            turnText: highlightedTurnText(seg, isActive: isPlayingTurn, activeTime: activeWordTime),
            doc: doc,
            isAmbient: store.config.ambientBilingualSubtitlesEnabled
                && store.meetingSessions.first { $0.id == doc.id }?.isAmbient == true,
            onReview: { review in
                store.onReviewSpeakerTurns?(doc.id, seg.speakerId, review)
            },
            onGuessConfirm: { name, addSample in
                store.onConfirmAmbientSpeaker?(doc.id, seg.speakerId, name, addSample)
            },
            onGuessUnknown: {
                store.onMarkAmbientSpeakerUnknown?(doc.id, seg.speakerId)
            },
            onGuessRename: { name, isMe, saveVoiceID in
                store.onRenameAmbientSpeaker?(doc.id, seg.speakerId, name, isMe, saveVoiceID)
            },
            onTagAsMe: {
                editingSpeakerId = nil
                highlightedSuggestionIndex = -1
                store.onTagMeetingSpeakerAsMe?(doc.id, seg.speakerId)
            },
            onRename: {
                editingSpeakerId = seg.speakerId
                editingSpeakerName = isUnnamed ? "" : spkLabel
                highlightedSuggestionIndex = -1
                speakerFieldFocused = true
            },
            onOpenProfile: { profile in
                openSpeakerProfile(profile, returnToMeetingId: doc.id)
            },
            onToggleFilter: {
                selectedSpeakerFilter = selectedSpeakerFilter == seg.speakerId ? nil : seg.speakerId
            },
            onPlayFrom: {
                audioPlayer.play(from: seg.start)
            },
            onTogglePlayPause: {
                audioPlayer.togglePlayPause()
            },
            onCopy: {
                store.onCopyText?("\(spkLabel): \(seg.text)")
            },
            onBookmark: {
                store.onToggleAmbientTurnBookmark?(doc.id, seg.id, seg.start, seg.end, seg.text, [spkLabel])
            }
        )
        }
    }

    /// A moment's `[14:22]` was clicked: play from there, show the transcript and highlight the turn.
    private func handleMomentJump(_ jump: MeetingMomentJump?) {
        guard let jump, let doc = store.selectedMeetingDocument, doc.id == jump.meetingId,
              // Not one from before a meeting was picked up from another device.
              jump.epoch == PlaybackHandoff.epoch
        else { return }
        if !sideBySideNotesActive { detailPane = .transcript }
        if audioPlayer.isAvailable {
            if !jump.autoplay { store.pendingMeetingJump = nil }
            audioPlayer.go(to: jump.timestampSeconds, autoplay: jump.autoplay)
        } else if !jump.autoplay {
            // The jump is still pending, and is made again once the audio is there.
            syncAudioPlayerToSelectedMeeting()
        }
        let target = jump.segmentId.flatMap { id in doc.segments.first { $0.id == id }?.id }
            ?? MeetingStore.extractContextWindow(
                timestamp: jump.timestampSeconds,
                from: MeetingStore.momentContextSegments(from: doc)).segmentId
        guard let target else { return }
        // Clear the turn filter if it would hide the target.
        if let filter = selectedSpeakerFilter, doc.segments.first(where: { $0.id == target })?.speakerId != filter {
            selectedSpeakerFilter = nil
        }
        momentHighlightSegmentId = target
        highlightNonce += 1
        let localNonce = highlightNonce
        let nonce = jump.nonce
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
            guard store.meetingMomentJump?.nonce == nonce, highlightNonce == localNonce else { return }
            withAnimation(.easeOut(duration: 0.4)) { momentHighlightSegmentId = nil }
        }
    }

    // MARK: Timeline ↔ Transcript sync

    private struct TranscriptScrollRequest: Equatable {
        let segmentId: String
        let nonce: Int
    }

    /// A click or scrub on the timeline was released: bring the transcript to that turn, even
    /// while paused (while playing, the playing-turn auto-scroll already follows).
    private func revealTranscriptTurn(at time: Double, in index: MeetingTimelineIndex) {
        guard let seg = index.nearestSegment(to: time) else { return }
        searchCursorTime = time
        focusTranscriptTurn(seg.id, highlight: !audioPlayer.isPlaying)
    }

    private func focusTranscriptTurn(_ segmentId: String, highlight: Bool) {
        transcriptScrollRequest = TranscriptScrollRequest(
            segmentId: segmentId, nonce: (transcriptScrollRequest?.nonce ?? 0) &+ 1)
        guard highlight else { return }
        highlightNonce += 1
        let nonce = highlightNonce
        momentHighlightSegmentId = segmentId
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            guard highlightNonce == nonce else { return }
            withAnimation(.easeOut(duration: 0.4)) { momentHighlightSegmentId = nil }
        }
    }

    /// ⌘G / ⇧⌘G / Return: jump playback + transcript to the next or previous search hit.
    private func stepSearchMatch(forward: Bool, index: MeetingTimelineIndex) {
        let matches = index.segments
        let base = audioPlayer.isAvailable ? audioPlayer.currentTime : searchCursorTime
        guard let i = MeetingTimelineSearch.step(starts: matches.map(\.start), from: base, forward: forward) else { return }
        let seg = matches[i]
        searchCursorTime = seg.start
        if audioPlayer.isAvailable { audioPlayer.seek(to: seg.start) }
        focusTranscriptTurn(seg.id, highlight: true)
    }

    private func searchMatchStepper(index: MeetingTimelineIndex) -> some View {
        let starts = index.segments.map(\.start)
        let base = audioPlayer.isAvailable ? audioPlayer.currentTime : searchCursorTime
        let ordinal = MeetingTimelineSearch.ordinal(starts: starts, at: base)
        return HStack(spacing: 1) {
            Text(ordinal.map { "\($0)/\(starts.count)" } ?? "\(starts.count) found")
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.trailing, 3)
            ForEach([false, true], id: \.self) { forward in
                Button {
                    stepSearchMatch(forward: forward, index: index)
                } label: {
                    Image(systemName: forward ? "chevron.down" : "chevron.up")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(forward ? "Next match (⌘G)" : "Previous match (⇧⌘G)")
                .accessibilityLabel(forward ? "Next match" : "Previous match")
            }
        }
        .fixedSize()
    }

    /// Re-transcribe / finalize progress, inline under the title of an open meeting.
    private func finalizingInlineBanner(docId: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let isThisMeeting = store.finalizingMeetingIds.contains(docId)
        let title = isThisMeeting
            ? "Re-transcribing this meeting"
            : (store.finalizingMeetingIds.isEmpty ? "Processing audio" : "Finalizing another meeting")
        return HStack(spacing: 8) {
            ProgressView()
                .controlSize(.mini)
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize()
            Text(store.meetingStatusMessage ?? "Re-transcribing and diarizing speakers…")
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            if isThisMeeting {
                Text("Transcript refreshes when done")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .layoutPriority(-1)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(shape.fill(Surface.control(scheme).opacity(scheme == .dark ? 0.6 : 0.9)))
        .overlay(alignment: .leading) {
            Capsule()
                .fill(Palette.accent)
                .frame(width: 2, height: 14)
                .padding(.leading, 0.5)
        }
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
        .accessibilityElement(children: .combine)
    }

    private func syncAudioPlayerToSelectedMeeting() {
        guard let doc = store.selectedMeetingDocument else {
            audioPlayer.stop()
            return
        }
        if let preview = store.previewAudioState {
            audioPlayer.applyPreviewState(
                sessionId: doc.id,
                duration: preview.duration,
                currentTime: preview.currentTime,
                micBins: preview.micBins,
                sysBins: preview.sysBins
            )
            return
        }
        let dir = MeetingStore.sessionDirectory(id: doc.id)
        let rev = "\(doc.endedAt ?? "")|\(Int((doc.metrics.durationSeconds * 10).rounded()))"
        audioPlayer.load(
            sessionId: doc.id,
            directory: dir,
            fallbackDuration: doc.metrics.durationSeconds,
            revision: rev
        )
        audioPlayer.updatePeerMutedSpans(segments: doc.segments)
    }

    private var meetingAudioPlayerBar: some View {
        PlayheadClockObserver(clock: audioPlayer.clock) { currentTime in
            let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
            let progress: Double = audioPlayer.duration > 0
                ? min(1, max(0, currentTime / audioPlayer.duration))
                : 0
            let rateLabel: String = {
                let r = audioPlayer.playbackRate
                if abs(r - round(r)) < 0.01 { return "\(Int(round(r)))×" }
                return String(format: "%.2g×", r)
            }()

            HStack(spacing: 8) {
                if audioPlayer.isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 24, height: 24)
                    Text("Preparing meeting audio…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                } else {
                    Button {
                        audioPlayer.togglePlayPause()
                    } label: {
                        ZStack {
                            Circle()
                                .fill(Palette.accent)
                            Image(systemName: audioPlayer.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(.white)
                                .offset(x: audioPlayer.isPlaying ? 0 : 0.8)
                        }
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(audioPlayer.isPlaying ? "Pause playback" : "Play meeting audio")

                    HStack(spacing: 3) {
                        Button {
                            audioPlayer.skip(by: -10)
                        } label: {
                            Image(systemName: "gobackward.10")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Skip back 10 seconds")

                        Button {
                            audioPlayer.skip(by: 10)
                        } label: {
                            Image(systemName: "goforward.10")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Skip forward 10 seconds")
                    }

                    Text(MeetingFormatting.clock(currentTime))
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(audioPlayer.isPlaying ? .primary : .secondary)
                        .frame(minWidth: 34, alignment: .trailing)

                    GeometryReader { geo in
                        let width = max(1, geo.size.width)
                        let filled = width * CGFloat(progress)
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.primary.opacity(scheme == .dark ? 0.14 : 0.11))
                                .frame(height: 4)
                            Capsule()
                                .fill(Palette.accent)
                                .frame(width: max(0, filled), height: 4)
                            Circle()
                                .fill(Palette.accent)
                                .frame(width: 10, height: 10)
                                .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                                .offset(x: min(max(0, filled - 5), max(0, width - 10)))
                        }
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    let ratio = min(1, max(0, Double(value.location.x / width)))
                                    audioPlayer.seek(to: ratio * audioPlayer.duration)
                                }
                        )
                    }
                    .frame(height: 20)

                    Text(MeetingFormatting.clock(audioPlayer.duration))
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .frame(minWidth: 34, alignment: .leading)

                    Button {
                        audioPlayer.cyclePlaybackRate()
                    } label: {
                        Text(rateLabel)
                            .onOneLine()
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .foregroundStyle(audioPlayer.playbackRate == 1.0 ? .secondary : Palette.accent)
                            .padding(.horizontal, 6)
                            .frame(height: 20)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(Surface.control(scheme))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("Change playback speed (1×, 1.25×, 1.5×, 2×)")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(shape.fill(Surface.card(scheme)))
            .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
        }
    }

    private func highlightedTurnText(_ seg: MeetingSegment, isActive: Bool, activeTime: Double?) -> Text {
        guard isActive, let activeTime, !seg.words.isEmpty else {
            return Text(seg.text).foregroundColor(.primary)
        }
        let activeIdx = MeetingAudioPlayer.activeWordIndex(in: seg.words, at: activeTime)
        var attributed = AttributedString()
        var isFirst = true
        for (idx, word) in seg.words.enumerated() {
            let token = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { continue }
            let attachedPunct = token.count == 1 && ",.!?;:)]}।".contains(token)
            if !isFirst && !attachedPunct {
                var space = AttributedString(" ")
                if let activeIdx, idx > activeIdx {
                    space.foregroundColor = .secondary
                } else {
                    space.foregroundColor = .primary
                }
                attributed.append(space)
            }
            var piece = AttributedString(token)
            if let activeIdx {
                if idx == activeIdx {
                    piece.foregroundColor = .primary
                    piece.backgroundColor = Color.primary.opacity(scheme == .dark ? 0.14 : 0.09)
                } else if idx < activeIdx {
                    piece.foregroundColor = .primary
                } else {
                    piece.foregroundColor = .secondary
                }
            } else {
                piece.foregroundColor = .primary
            }
            attributed.append(piece)
            isFirst = false
        }
        return Text(attributed)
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
        let oldTitle = store.selectedMeetingDocument?.title
        store.onRenameMeetingTitle?(docId, title)
        if oldTitle != title, store.config.meetingAlbumArtEnabled, store.imageModelAvailable,
           var doc = store.selectedMeetingDocument, doc.id == docId
        {
            doc.title = title
            Task { await loadOrGenerateMeetingCover(for: doc, force: true) }
        }
    }

    private func commitLiveTitleRename() {
        let title = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        editingLiveTitle = false
        guard !title.isEmpty else { return }
        store.onRenameActiveMeetingTitle?(title)
    }

    private func copyMeetingContent(_ text: String) {
        store.onCopyText?(text)
        copiedMeetingFeedback = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            copiedMeetingFeedback = false
        }
    }

    private func plainTextExport(for doc: MeetingTranscriptDocument, notes: String) -> String {
        var lines: [String] = [doc.title, ""]
        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNotes.isEmpty {
            lines.append("Notes:")
            lines.append(trimmedNotes)
            lines.append("")
            lines.append("Transcript:")
        }
        for seg in doc.segments {
            lines.append("[\(MeetingFormatting.clock(seg.start))] \(doc.resolvedLabel(for: seg.speakerId)): \(seg.text)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func combinedMarkdown(for doc: MeetingTranscriptDocument, notes: String) -> String {
        let isSelected = store.selectedMeetingId == doc.id
        return combinedMarkdown(
            for: doc, notes: notes,
            agentSurface: isSelected ? store.selectedMeetingAgentSurface : nil,
            panelState: isSelected ? store.selectedMeetingAgentPanelState : MeetingAgentPanelState())
    }

    /// Notes, then each agent panel as `## <title>` (merged check-offs), then the transcript.
    private func combinedMarkdown(
        for doc: MeetingTranscriptDocument, notes: String, agentSurface: MeetingAgentSurface?,
        panelState: MeetingAgentPanelState
    ) -> String {
        MeetingExport.combinedMarkdown(for: doc, notes: notes, agentSurface: agentSurface, panelState: panelState)
    }

    /// Reopens the collapsed companion rail. Shows "Agent" with a caret-orange dot when panels
    /// changed while the rail was closed, so live arrivals never move the layout on their own.
    private var companionRailToggleButton: some View {
        let hasPanels = store.selectedMeetingHasAgentPanels
        let opensAgent = hasPanels && (store.hasUnseenAgentPanelsUpdate || !store.selectedMeetingHasNotesOrMoments)
        let dot: Color? = store.hasUnseenAgentPanelsUpdate
            ? Palette.accent
            : (store.selectedMeetingHasNotesOrMoments ? Palette.accent : nil)
        return Button {
            withAnimation(.snappy(duration: 0.22)) {
                if opensAgent {
                    store.showAgentPanels()
                } else {
                    store.meetingNotesPaneOverride = true
                    store.selectCompanionRailTab(.notes)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: opensAgent ? "sidebar.right" : "note.text")
                    .font(.system(size: 10.5, weight: .medium))
                Text(opensAgent ? "Agent" : "Notes")
                if let dot {
                    Circle()
                        .fill(dot)
                        .frame(width: 5, height: 5)
                }
            }
        }
        .buttonStyle(MatteButtonStyle())
        .help(
            opensAgent
                ? (store.hasUnseenAgentPanelsUpdate ? "Agent panels updated" : "Show Agent Panels")
                : (store.selectedMeetingHasNotesOrMoments ? "Show Notes" : "Add Notes"))
    }
}

/// Isolated transcript turn row that owns its own local `@State private var isHovered` so
/// hovering or scrolling across hundreds of turns never invalidates `HomeNotetakerView` or
/// `MeetingMultitrackTimeline`.
private struct TranscriptTurnRowContainer: View {
    let seg: MeetingSegment
    let spkLabel: String
    let isYou: Bool
    let isUnnamed: Bool
    let color: Color
    let isPlayingTurn: Bool
    let isAudioPlaying: Bool
    let isAudioAvailable: Bool
    let isFilteredToSpeaker: Bool
    let insideOverlapGroup: Bool
    let collabDisplayName: String
    let segProfile: SpeakerVoiceprintStore.Entry?
    /// Non-nil while the speaker's name is an unconfirmed voiceprint guess (`Mayank ?`).
    let unsure: AmbientSpeakerInfo?
    let directory: URL
    let profiles: [SpeakerVoiceprintStore.Entry]
    let scheme: ColorScheme
    let turnText: Text
    var doc: MeetingTranscriptDocument? = nil
    var isAmbient = false
    let onReview: (SpeakerTurnReview) -> Void
    let onGuessConfirm: (_ name: String, _ addSampleToVoiceID: Bool) -> Void
    let onGuessUnknown: () -> Void
    let onGuessRename: (_ name: String, _ isMe: Bool, _ saveVoiceID: Bool) -> Void
    let onTagAsMe: () -> Void
    let onRename: () -> Void
    let onOpenProfile: (SpeakerVoiceprintStore.Entry) -> Void
    let onToggleFilter: () -> Void
    let onPlayFrom: () -> Void
    let onTogglePlayPause: () -> Void
    let onCopy: () -> Void
    let onBookmark: () -> Void

    @State private var isHovered = false
    @State private var showingGuess = false

    private var isAmbientSession: Bool { doc?.isAmbient == true }

    /// Force Click. Not while the session is sealed or anything is locked.
    private func bookmarkIfOpen() {
        guard !seg.isProvisional, !seg.isPeerMuted,
              TranscriptGate.shared.refusal(for: directory, isAmbient: isAmbientSession) == nil else { return }
        onBookmark()
    }

    /// Rename / filter / play / copy actions for this turn's speaker.
    @ViewBuilder
    private var speakerMenuItems: some View {
        if !isUnnamed && !seg.isProvisional && !seg.isPeerMuted && doc?.collab == nil {
            Button("Mark only this turn as Unknown") {
                onReview(.init(excluded: [seg.id]))
            }
            Divider()
        }
        if !isYou {
            Button("That’s me (\(collabDisplayName))") {
                onTagAsMe()
            }
            Divider()
        }
        Button(isUnnamed ? "Name \(spkLabel)…" : "Rename \(spkLabel)…") {
            onRename()
        }
        if let segProfile {
            Button("Open \(segProfile.name)’s Profile…") {
                onOpenProfile(segProfile)
            }
        }
        Button(isFilteredToSpeaker ? "Show All Speakers" : "Filter to \(spkLabel)") {
            onToggleFilter()
        }
        if isAudioAvailable {
            Divider()
            Button("Play from \(MeetingFormatting.clock(seg.start))") {
                onPlayFrom()
            }
        }
        Divider()
        Button("Copy Turn") {
            onCopy()
        }
    }

    /// `Mayank ?`: click for the 1-click confirm / switch / mark-unknown popover; the usual
    /// speaker actions stay on right-click.
    private func unsureSpeakerLabel(_ unsure: AmbientSpeakerInfo) -> some View {
        Button { showingGuess = true } label: {
            UnsureSpeakerName(
                name: spkLabel, isUnsure: true,
                font: .system(size: 11.5, weight: .semibold), color: color)
                .overlay(alignment: .bottom) { DottedUnderline(color: color).offset(y: 2) }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        // Lines up with the menu-button names of the other speakers.
        .padding(.horizontal, 3)
        .help(AmbientSpeakerToken.tooltip(for: unsure))
        .accessibilityLabel(AmbientSpeakerToken.accessibilityLabel(for: unsure))
        .accessibilityHint("Opens confirm or change")
        .popover(isPresented: $showingGuess, arrowEdge: .bottom) {
            AmbientSpeakerRenamePopover(
                speaker: unsure,
                directory: directory,
                profiles: profiles,
                savesVoiceIDForNewNames: true,
                onCommit: { name, isMe, saveVoiceID in
                    showingGuess = false
                    onGuessRename(name, isMe, saveVoiceID)
                },
                onConfirm: { name, addSample in
                    showingGuess = false
                    onGuessConfirm(name, addSample)
                },
                onMarkUnknown: {
                    showingGuess = false
                    onGuessUnknown()
                },
                onCancel: { showingGuess = false },
                turn: seg.isProvisional ? nil : (seg.id, MeetingFormatting.clock(seg.start)),
                onReview: doc?.collab == nil ? { review in
                    showingGuess = false
                    onReview(review)
                } : nil,
                unlockedDoc: doc
            )
        }
        .contextMenu { speakerMenuItems }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Capsule()
                .fill(isPlayingTurn ? Palette.accent.opacity(0.82) : Color.clear)
                .frame(width: 2)
                .padding(.vertical, 3)
                .padding(.trailing, 7)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if !isUnnamed {
                        Circle().fill(color).frame(width: 6, height: 6)
                    }
                    if let unsure {
                        unsureSpeakerLabel(unsure)
                    } else {
                    Menu {
                        speakerMenuItems
                    } label: {
                        if isUnnamed {
                            HStack(spacing: 4.5) {
                                Circle()
                                    .strokeBorder(color.opacity(0.85), lineWidth: 1.4)
                                    .frame(width: 6, height: 6)
                                Text(spkLabel)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.secondary)
                                if isHovered {
                                    Text("· Name")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(color.opacity(0.85))
                                }
                            }
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(
                                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                    .strokeBorder(
                                        color.opacity(isHovered ? 0.50 : 0.28),
                                        style: StrokeStyle(lineWidth: 0.75, dash: [2.5, 2])
                                    )
                            )
                        } else {
                            Text(spkLabel)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(color)
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(isUnnamed ? "Unnamed speaker — click to assign a name" : "Click to rename, filter, or open speaker profile")
                    }

                    Button {
                        if isAudioAvailable {
                            onPlayFrom()
                        }
                    } label: {
                        Text(MeetingFormatting.clock(seg.start))
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(
                                isPlayingTurn
                                    ? Color.primary.opacity(0.72)
                                    : (isHovered && isAudioAvailable ? Color.primary.opacity(0.72) : Color.secondary)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!isAudioAvailable)
                    .help(isAudioAvailable ? "Play audio from \(MeetingFormatting.clock(seg.start))" : "")

                    if seg.isOverlap && !insideOverlapGroup {
                        Text("overlap")
                            .onOneLine()
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.orange)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Color.orange.opacity(0.14)))
                    }
                    Spacer()
                    if isAudioAvailable {
                        Button {
                            if isPlayingTurn && isAudioPlaying {
                                onTogglePlayPause()
                            } else {
                                onPlayFrom()
                            }
                        } label: {
                            Image(systemName: (isPlayingTurn && isAudioPlaying) ? "pause.fill" : "play.fill")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(isPlayingTurn ? Color.primary.opacity(0.72) : Color.secondary)
                                .frame(width: 20, height: 14)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .opacity((isHovered || isPlayingTurn) ? 1 : 0)
                        .allowsHitTesting(isHovered || isPlayingTurn)
                        .help((isPlayingTurn && isAudioPlaying) ? "Pause playback" : "Play from \(MeetingFormatting.clock(seg.start))")
                    }
                    Button {
                        onCopy()
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .opacity(isHovered ? 1 : 0)
                    .allowsHitTesting(isHovered)
                    .help("Copy turn")
                    if let clip = TranscriptClip(
                        turn: seg, speaker: spkLabel, clock: MeetingFormatting.clock(seg.start), session: directory,
                        isAmbient: isAmbientSession, hasAudio: isAudioAvailable)
                    {
                        TranscriptDragHandle(clip: clip, onForceClick: bookmarkIfOpen)
                            .opacity(isHovered ? 1 : 0)
                            .allowsHitTesting(isHovered)
                    }
                }
                .frame(minHeight: 16)

                turnText
                    .font(.system(size: 12.5))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .bilingualSubtitle(for: seg, sessionID: doc?.id ?? "", isAmbient: isAmbient, size: 12)
            }
        }
        .padding(.leading, 4)
        .padding(.trailing, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(
                    isPlayingTurn
                        ? Color.primary.opacity(scheme == .dark ? 0.055 : 0.045)
                        : (isHovered ? Surface.wash(scheme) : Color.clear)
                )
                .allowsHitTesting(false)
        )
        .background(ForceClickArea(action: bookmarkIfOpen))
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

/// Plain macOS `TextField` with a static SwiftUI placeholder overlay so focusing/blurring never
/// shifts the placeholder when AppKit swaps `NSTextFieldCell` for the window's field editor.
struct StablePlaceholderTextField: View {
    let placeholder: String
    @Binding var text: String
    var font: Font = .system(size: 12)
    var placeholderColor: Color = Color(nsColor: .placeholderTextColor)

    var body: some View {
        ZStack(alignment: .leading) {
            if text.isEmpty {
                Text(placeholder)
                    .font(font)
                    .foregroundStyle(placeholderColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.leading, 2)
                    .allowsHitTesting(false)
            }
            TextField("", text: $text)
                .textFieldStyle(.plain)
                .font(font)
                .accessibilityLabel(placeholder)
        }
    }
}

/// Observes `MeetingAudioPlayer.PlayheadClock` in isolation so 30 Hz playhead ticks only
/// re-render the subtree inside `content` instead of invalidating `HomeNotetakerView.body`.
private struct PlayheadClockObserver<Content: View>: View {
    @ObservedObject var clock: MeetingAudioPlayer.PlayheadClock
    @ViewBuilder let content: (Double) -> Content

    var body: some View {
        content(clock.currentTime)
    }
}

private struct MeetingLiveLevelMetersView: View {
    let isMeetingPaused: Bool
    let dualChannel: Bool
    let micLevel: (() -> Float)?
    let sysLevel: (() -> Float)?

    var body: some View {
        if isMeetingPaused {
            HStack(spacing: 8) {
                meterPill(label: "Mic", value: 0)
                if dualChannel {
                    meterPill(label: "Call", value: 0)
                }
            }
        } else {
            TabVisibilityReader { isActiveTab, windowOnScreen in
                let shouldTick = isActiveTab && windowOnScreen
                if shouldTick {
                    TimelineView(.animation(minimumInterval: 0.1, paused: !shouldTick)) { _ in
                        HStack(spacing: 8) {
                            meterPill(label: "Mic", value: micLevel?() ?? 0)
                            if dualChannel {
                                meterPill(label: "Call", value: sysLevel?() ?? 0)
                            }
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        meterPill(label: "Mic", value: 0)
                        if dualChannel {
                            meterPill(label: "Call", value: 0)
                        }
                    }
                }
            }
        }
    }

    private func meterPill(label: String, value: Float) -> some View {
        let clamped = CGFloat(min(1, max(0, value)))
        return HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.1))
                    if clamped > 0.015 {
                        Capsule().fill(Palette.accent)
                            .frame(width: max(3, geo.size.width * clamped))
                    }
                }
            }
            .frame(width: 28, height: 4)
        }
    }
}

/// Keep decode completions local to a visible thumbnail. Updating the shared prefetch queue
/// on every cache miss would invalidate the entire library and restart the row task.
private struct MeetingRowSleeve: View {
    let url: URL?
    let revision: Int
    let canGenerate: Bool
    let generating: Bool
    let fallback: (Color, Color, Color)
    let onMissing: () -> Void
    @State private var decoded: (url: URL, revision: Int, asset: CoverAsset)?
    @State private var attemptedKey: String?

    var body: some View {
        let asset = (decoded?.url == url && decoded?.revision == revision) ? decoded?.asset : url.flatMap(CoverAsset.memory)
        let targetKey = url.map { "\($0.path)|\(revision)|\(canGenerate)" }
        FramelessAlbumSleeve(
            image: asset?.image, palette: asset?.palette,
            fallbackColors: (fallback.0, fallback.1), thirdFallbackColor: fallback.2,
            size: 46, cornerRadius: 7, glowStyle: .crispThumb,
            isGenerating: generating, imageRevision: revision
        )
        .background {
            if let url, let targetKey, asset == nil, attemptedKey != targetKey {
                TabVisibilityReader { active, _ in
                    Color.clear
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .task(id: "\(targetKey)|\(active)") {
                            guard active else { return }
                            if decoded?.url == url, decoded?.revision == revision { return }
                            let loaded = await PageLoading.run { CoverAsset.load(url) }
                            guard !Task.isCancelled else { return }
                            decoded = loaded.map { (url, revision, $0) }
                            attemptedKey = targetKey
                            if loaded == nil && canGenerate { onMissing() }
                        }
                }
            }
        }
        .onDisappear {
            decoded = nil
            attemptedKey = nil
        }
    }
}
