import SwiftUI
import YapCore

/// The Meetings tab. One navigation stack, and at its top a switch between its two halves:
///
///   Meetings    record one, and every meeting there is: recorded here or sent by the Mac
///   Dictation   the microphone, and what was dictated
///
/// A meeting opens `MeetingDetailView`; the one being recorded opens `LiveMeetingView`.
struct MeetingsTabView: View {
    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        // The pages are on the model's `meetingsNavigation`, so a link can replace them: a page
        // asked for from outside (the Live Activity's tap, `yap://meeting/live`) is there
        // before this tab is drawn, and a link to the tab itself empties it
        // (`YapAppModel.showMeetingsTab`).
        NavigationStack(path: $model.meetingsNavigation.path) {
            Group {
                switch model.meetingsSegment {
                case .meetings:
                    MeetingsLibraryView(path: $model.meetingsNavigation.path)
                case .dictation:
                    DictateContentView()
                }
            }
            .navigationTitle(model.meetingsSegment.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker("Show", selection: $model.meetingsSegment) {
                        ForEach(YapMeetingsSegment.allCases, id: \.self) { segment in
                            Text(segment.rawValue).tag(segment)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 228)
                    .accessibilityIdentifier("meetings_segment_picker")
                }
            }
            .navigationDestination(for: YapMeetingsRoute.self) { route in
                switch route {
                case .live:
                    LiveMeetingView(path: $model.meetingsNavigation.path)
                case .meeting(let id):
                    MeetingDetailView(meetingID: id)
                }
            }
        }
        // Dictation is the root of the stack: it is never shown under a meeting.
        .onChange(of: model.meetingsSegment) { _, segment in
            if segment == .dictation, !model.meetingsNavigation.path.isEmpty {
                model.meetingsNavigation.path = []
            }
        }
    }
}

// MARK: - Meetings

/// The meetings half: a paired Mac's session, the record composer, and the library.
private struct MeetingsLibraryView: View {
    @Binding var path: [YapMeetingsRoute]

    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var library: YapEditorialLibraryModel

    @State private var query = ""
    @State private var isSearching = false
    @State private var filter: YapMeetingLibraryFilter = .all
    @State private var renaming: YapMeetingLibraryEntry?
    @State private var titleDraft = ""
    @State private var deleting: YapMeetingLibraryEntry?
    @FocusState private var searchFocused: Bool

    /// What the list is made from. While a meeting is recorded the page is drawn again far
    /// more often than any of it changes.
    private struct Request: Equatable {
        var entries: [YapMeetingLibraryEntry]
        var filter: YapMeetingLibraryFilter
        var query: String
        /// "Today" and "Yesterday" move on at midnight.
        var today: String
    }

    private struct Listing {
        var count: Int
        var days: [YapMeetingLibraryDay]
    }

    /// What one row shows.
    private struct RowKey: Equatable {
        var entry: YapMeetingLibraryEntry
        var snippet: String?
        var isPrivacyLocked: Bool
        var hasRule: Bool
    }

    @State private var listingMemo = YapMemo<Request, Listing>()

    private var listing: Listing {
        let request = Request(
            entries: library.entries, filter: filter, query: query,
            today: YapVibesDates.dayKey(for: Date(), calendar: .current)
        )
        return listingMemo.value(for: request) {
            // Meetings only: an Ambient moment is on the Ambient tab and in Vibes.
            let meetings = request.entries.filter { !$0.isAmbient && !$0.isRecording }
            return Listing(
                count: meetings.count,
                days: YapMeetingLibrary.days(
                    YapMeetingLibrary.filtered(meetings, filter: request.filter, query: request.query)
                )
            )
        }
    }

    var body: some View {
        let listing = listing
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let remote = model.remoteMacSession {
                    YapRemoteMacSessionCard(session: remote)
                        .padding(.bottom, 12)
                }

                MeetingRecordComposerCard(path: $path)

                if let message = model.ambientStatusMessage {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.yap(13, relativeTo: .footnote))
                        .foregroundStyle(YapTheme.danger)
                        .padding(.top, 8)
                        .accessibilityIdentifier("meetings_status_message")
                }

                header(count: listing.count)
                    .padding(.top, 26)

                if listing.count == 0 {
                    emptyLibrary
                } else if listing.days.isEmpty {
                    noMatches
                } else {
                    ForEach(listing.days) { day in
                        dayHeader(day)
                        ForEach(day.entries) { entry in
                            let key = RowKey(
                                entry: entry,
                                snippet: entry.isLocked ? nil : YapMeetingLibrary.snippet(entry, for: query),
                                isPrivacyLocked: model.settings.privacyLockEnabled,
                                hasRule: entry.id != day.entries.first?.id
                            )
                            // One view for each meeting, rule and all: the list can then tell
                            // how many it has without making every one of them.
                            YapStable(key) {
                                VStack(spacing: 0) {
                                    if key.hasRule {
                                        YapHairline(faint: true)
                                            // Past the sleeve, so the covers stand in one column.
                                            .padding(.leading, 68)
                                    }
                                    row(entry, snippet: key.snippet, isPrivacyLocked: key.isPrivacyLocked)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, YapEditorialPalette.margin)
            .padding(.top, 10)
            .padding(.bottom, 32)
        }
        .scrollDismissesKeyboard(.interactively)
        .yapEditorialCanvas()
        .toolbar {
            #if DEBUG
            ToolbarItem(placement: .topBarTrailing) {
                debugMenu
            }
            #endif
        }
        .alert("Meeting Title", isPresented: Binding(
            get: { renaming != nil },
            set: { if !$0 { renaming = nil } }
        )) {
            TextField("Title", text: $titleDraft)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                if let renaming {
                    model.renameMeeting(id: renaming.id, to: titleDraft)
                }
            }
        }
        .confirmationDialog(
            "Delete Meeting?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible,
            presenting: deleting
        ) { entry in
            Button("Delete Meeting", role: .destructive) {
                model.deleteMeeting(id: entry.id)
            }
        } message: { entry in
            Text("“\(entry.title)”, its transcript and its marked moments are removed from this iPhone. This can't be undone.")
        }
    }

    // MARK: Header, Search & Filters

    private func header(count: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Meetings")
                    .font(.yap(22, .bold, relativeTo: .title2, limit: 1.3))
                    .tracking(-0.4)
                    .accessibilityAddTraits(.isHeader)
                if count > 0 {
                    YapCountBadge(count: count)
                }
                Spacer(minLength: 8)
                if count > 0, !isSearching {
                    Button {
                        withAnimation(.snappy(duration: 0.2)) { isSearching = true }
                        searchFocused = true
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.yap(16, .medium, relativeTo: .body, limit: 1.2))
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 36, alignment: .trailing)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Search Meetings")
                    .accessibilityIdentifier("meetings_search_button")
                }
            }

            if isSearching {
                YapEditorialSearchField(
                    prompt: "Titles, people, what was said",
                    text: $query,
                    isFocused: $searchFocused,
                    onCancel: {
                        query = ""
                        searchFocused = false
                        withAnimation(.snappy(duration: 0.2)) { isSearching = false }
                    }
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
                .accessibilityIdentifier("meetings_search_field")
            }

            if count > 0 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(YapMeetingLibraryFilter.allCases) { option in
                            Button(option.rawValue) {
                                withAnimation(.snappy(duration: 0.2)) { filter = option }
                            }
                            .buttonStyle(YapChipButtonStyle(selected: filter == option))
                            .accessibilityAddTraits(filter == option ? .isSelected : [])
                            .accessibilityIdentifier("meetings_filter_\(option.id)")
                        }
                    }
                }
                .scrollClipDisabled()
            }
        }
        .padding(.bottom, 6)
    }

    private func dayHeader(_ day: YapMeetingLibraryDay) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(day.label)
                .font(.yap(12, .semibold, relativeTo: .caption1, limit: 1.3))
                .foregroundStyle(.secondary)
            Text("\(day.entries.count)")
                .font(.yap(12, mono: true, relativeTo: .caption1, limit: 1.3))
                .foregroundStyle(.tertiary)
        }
        .padding(.top, 18)
        .padding(.bottom, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(day.label), \(VibeFormat.count(day.entries.count, "meeting"))")
        .accessibilityAddTraits(.isHeader)
    }

    // MARK: Rows

    @ViewBuilder
    private func row(_ entry: YapMeetingLibraryEntry, snippet: String?, isPrivacyLocked: Bool) -> some View {
        if entry.isLocked {
            MeetingLibraryRow(entry: entry, snippet: nil, isPrivacyLocked: true)
                .accessibilityIdentifier("meetings_row_locked")
        } else {
            NavigationLink(value: YapMeetingsRoute.meeting(entry.id)) {
                MeetingLibraryRow(
                    entry: entry,
                    snippet: snippet,
                    isPrivacyLocked: isPrivacyLocked
                )
            }
            .buttonStyle(MeetingRowButtonStyle())
            .accessibilityIdentifier("meetings_row_\(entry.id)")
            .contextMenu {
                Button {
                    titleDraft = entry.title
                    renaming = entry
                } label: {
                    Label("Rename", systemImage: "pencil")
                }
                if !entry.brief.isEmpty {
                    Button {
                        model.copyToClipboard(entry.shareableBrief)
                    } label: {
                        Label("Copy Brief", systemImage: "doc.on.doc")
                    }
                    ShareLink(item: entry.shareableBrief)
                }
                if entry.session != nil {
                    Button(role: .destructive) {
                        deleting = entry
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
        }
    }

    // MARK: Empty

    private var emptyLibrary: some View {
        VStack(spacing: 10) {
            YapEditorialCoverSleeve(seed: "meetings-empty", style: .heroMedium, glyph: "person.2.wave.2")
                .padding(.bottom, 8)
            Text("No Meetings Yet")
                .font(.yap(18, .semibold, relativeTo: .headline))
            Text("Tap Record and put the iPhone on the table. Yap writes down who said what, and keeps the decisions and the things to do.")
                .font(.yap(15, relativeTo: .subheadline))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text("Meetings from a paired Mac show up here too.")
                .font(.yap(13, relativeTo: .footnote))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
            #if DEBUG
            Button("Load Sample Meetings") {
                model.seedSampleConversation()
            }
            .buttonStyle(YapMatteButtonStyle())
            .padding(.top, 8)
            .accessibilityIdentifier("meetings_empty_load_sample")
            #endif
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.top, 44)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings_empty_state")
    }

    private var noMatches: some View {
        VStack(spacing: 6) {
            Text("No Matches")
                .font(.yap(16, .semibold, relativeTo: .headline))
            Text(query.isEmpty ? "No meeting fits this filter." : "Nothing in a title, a summary or a transcript matches “\(query)”.")
                .font(.yap(14, relativeTo: .subheadline))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if filter != .all {
                Button("Show All Meetings") {
                    withAnimation(.snappy(duration: 0.2)) { filter = .all }
                }
                .buttonStyle(YapQuietActionStyle(emphasized: true))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 40)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings_no_matches")
    }

    #if DEBUG
    /// Debug builds only: something to look at the populated tab with.
    private var debugMenu: some View {
        Menu {
            Button {
                model.seedSampleConversation()
            } label: {
                Label("Load Sample Meetings & Moments", systemImage: "text.bubble")
            }
            Button {
                model.setSampleRemoteMacSession(model.remoteMacSession == nil ? .debugSample : nil)
            } label: {
                Label(
                    model.remoteMacSession == nil ? "Show Sample Mac Session" : "Hide Sample Mac Session",
                    systemImage: "desktopcomputer"
                )
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("More")
        .accessibilityIdentifier("meetings_more_menu")
    }
    #endif
}

/// A row that dims under the finger, with no card to light up.
private struct MeetingRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.55 : 1)
            .contentShape(Rectangle())
    }
}

// MARK: - Library Row

/// One meeting in the list, straight on the canvas: its sleeve, its title, one monospaced
/// line of facts, and one line of what came out of it.
struct MeetingLibraryRow: View {
    let entry: YapMeetingLibraryEntry
    /// The line a search found, shown in place of the summary.
    var snippet: String?
    /// Privacy Lock is on: the row says so where it says where the meeting came from.
    var isPrivacyLocked = false

    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: 12) {
            YapEditorialCoverSleeve(meeting: entry, style: .crispThumb)

            VStack(alignment: .leading, spacing: 3) {
                Text(entry.title)
                    .font(.yap(15, .semibold, relativeTo: .subheadline))
                    .tracking(-0.2)
                    .foregroundStyle(YapEditorialPalette.ink)
                    .lineLimit(1)
                Text(meta)
                    .font(.yap(12, relativeTo: .caption1).monospacedDigit())
                    .foregroundStyle(.secondary)
                    // One line; at the accessibility sizes it may take a second.
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                    .truncationMode(.tail)
                detail
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                Image(systemName: entry.isLocked || isPrivacyLocked ? "lock.fill" : (entry.source == .mac ? "desktopcomputer" : "iphone"))
                    .font(.yap(12, relativeTo: .caption1, limit: 1.2))
                    .foregroundStyle(.tertiary)
                if !entry.isLocked {
                    Image(systemName: "chevron.right")
                        .font(.yap(11, .semibold, relativeTo: .caption2, limit: 1.2))
                        .foregroundStyle(.quaternary)
                }
            }
            .accessibilityHidden(true)
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
    }

    /// "2:15 PM · 24:10 · Maya, You · 3,120 words".
    private var meta: String {
        var parts = [entry.startedAt.formatted(date: .omitted, time: .shortened)]
        if entry.durationSeconds > 0 { parts.append(YapEditorialFormat.clock(entry.durationSeconds)) }
        if !entry.isLocked {
            if let speakers = entry.speakerLine { parts.append(speakers) }
            if entry.wordCount > 0 { parts.append(YapEditorialFormat.words(entry.wordCount)) }
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var detail: some View {
        if entry.isLocked {
            Text("Kept private")
                .font(.yap(12, relativeTo: .caption1))
                .foregroundStyle(.tertiary)
        } else if let snippet {
            Text(snippet)
                .font(.yap(12, relativeTo: .caption1))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } else if entry.source == .mac, let summary = entry.brief.summary {
            Text(summary)
                .font(.yap(12, relativeTo: .caption1))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } else if entry.vibeMood != nil || entry.briefBadge != nil {
            HStack(spacing: 6) {
                if let mood = entry.vibeMood {
                    Circle()
                        .fill(YapEditorialPalette.paperMood(mood, scheme))
                        .frame(width: 6, height: 6)
                    Text(mood.label)
                }
                if entry.vibeMood != nil, entry.briefBadge != nil {
                    Text("·").foregroundStyle(.tertiary)
                }
                if let badge = entry.briefBadge {
                    Text(badge)
                }
            }
            .font(.yap(12, relativeTo: .caption1))
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
    }

    private var accessibilityLabel: String {
        var parts = [entry.title, entry.startedAt.formatted(date: .abbreviated, time: .shortened)]
        if entry.isLocked {
            parts.append("Kept private")
        } else {
            if entry.durationSeconds > 0 { parts.append(VibeFormat.duration(entry.durationSeconds)) }
            if let speakers = entry.speakerLine { parts.append(speakers) }
            if let badge = entry.briefBadge { parts.append(badge) }
            parts.append(entry.source == .mac ? "From your Mac" : "Recorded on this iPhone")
            if isPrivacyLocked { parts.append("What was said is hidden by Privacy Lock") }
        }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Record Composer

/// Where a meeting is started, and where the one being recorded lives while it runs.
///
///   Idle        a title, if you want one, and Record. Under it: where the audio goes.
///   Recording   the clock and the microphone's level; a tap opens the live workspace.
///               Under it: Pause, Bookmark, Stop.
struct MeetingRecordComposerCard: View {
    @Binding var path: [YapMeetingsRoute]

    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var visual = YapVisualCaptureService.shared
    @State private var title = ""
    @FocusState private var titleFocused: Bool

    var body: some View {
        Group {
            if model.activeMeeting != nil {
                recording
            } else {
                idle
            }
        }
        .animation(.snappy(duration: 0.22), value: model.activeMeeting?.id)
        .animation(.snappy(duration: 0.2), value: model.isMeetingPaused)
    }

    // MARK: Idle

    private var idle: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "note.text")
                    .font(.yap(15, .medium, relativeTo: .subheadline, limit: 1.2))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Meeting title (optional)", text: $title)
                    .font(.yap(16, relativeTo: .body))
                    .submitLabel(.go)
                    .focused($titleFocused)
                    .onSubmit(start)
                    .accessibilityIdentifier("meetings_title_field")
                Button(action: start) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(YapEditorialPalette.accentInk)
                            .frame(width: 7, height: 7)
                        Text("Record")
                    }
                }
                .buttonStyle(YapRecordButtonStyle())
                .accessibilityLabel("Record Meeting")
                .accessibilityIdentifier("meeting_toggle_button")
            }
            .padding(.leading, 14)
            .padding(.trailing, 10)
            .padding(.vertical, 10)

            YapHairline(faint: true)

            HStack(spacing: 8) {
                Text(routeCaption)
                    .font(.yap(12, relativeTo: .caption1))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .accessibilityIdentifier("meetings_route_caption")
                Spacer(minLength: 6)
                Button {
                    visual.openCamera(from: .meetingsTab)
                } label: {
                    Label("Snap Whiteboard", systemImage: "camera.viewfinder")
                }
                .buttonStyle(YapQuietActionStyle(emphasized: true))
                .accessibilityIdentifier("meetings_snap_button")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 3)
        }
        .yapEditorialCard()
    }

    private func start() {
        titleFocused = false
        YapHaptics.medium()
        if model.startMeeting(titled: title) {
            title = ""
        }
    }

    /// "On device · Parakeet", the Mac the audio is streamed to, or that Ambient Listening
    /// carries on underneath.
    private var routeCaption: String {
        let engine: String
        if let mac = model.ambientStreamingMacName {
            engine = "Streaming · \(mac)"
        } else {
            switch model.effectiveSpeechEngine {
            case .parakeetLocal: engine = "On device · Parakeet"
            case .appleOnDevice: engine = "On device · Apple Speech"
            }
        }
        return model.isAmbientListening ? "\(engine) · Ambient stays on" : engine
    }

    // MARK: Recording

    private var recording: some View {
        VStack(spacing: 0) {
            Button {
                path.append(.live)
            } label: {
                HStack(spacing: 9) {
                    YapPulsingDot(isActive: !model.isMeetingPaused)
                    YapTicker(anchor: model.meetingClockAnchor, isRunning: model.isMeetingClockRunning) { now in
                        Text("\(model.isMeetingPaused ? "Paused" : "Recording") \(YapEditorialFormat.clock(model.meetingElapsed(at: now) ?? 0))")
                            .font(.yap(15, .semibold, mono: true, relativeTo: .subheadline, limit: 1.2))
                            .foregroundStyle(YapEditorialPalette.ink)
                    }
                    YapObserving(model.levelMeter) { meter in
                        YapLiveLevelBar(level: meter.level, isActive: !model.isMeetingPaused, segments: 10)
                    }
                    Spacer(minLength: 4)
                    HStack(spacing: 3) {
                        Text("Open Live Workspace")
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Image(systemName: "chevron.right")
                            .imageScale(.small)
                    }
                    .font(.yap(13, .semibold, relativeTo: .footnote, limit: 1.2))
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 13)
                .contentShape(Rectangle())
            }
            .buttonStyle(MeetingRowButtonStyle())
            .accessibilityLabel(model.isMeetingPaused ? "Meeting paused. Open live workspace" : "Recording meeting. Open live workspace")
            .accessibilityIdentifier("meetings_open_live_button")

            YapHairline(faint: true)

            HStack(spacing: 8) {
                Button {
                    YapHaptics.light()
                    model.setMeetingPaused(!model.isMeetingPaused)
                } label: {
                    Label(
                        model.isMeetingPaused ? "Resume" : "Pause",
                        systemImage: model.isMeetingPaused ? "play.fill" : "pause.fill"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(YapMatteButtonStyle())
                .accessibilityIdentifier("meeting_pause_button")

                Button {
                    model.markMoment()
                } label: {
                    Label("Bookmark", systemImage: "bookmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(YapMatteButtonStyle())
                .accessibilityIdentifier("ambient_mark_moment_button")

                Button {
                    YapHaptics.medium()
                    stop()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(YapMatteButtonStyle(tint: YapEditorialPalette.stop))
                .accessibilityLabel("End and Save Meeting")
                .accessibilityIdentifier("meeting_toggle_button")
            }
            .padding(10)
        }
        .yapEditorialCard(wash: YapEditorialPalette.accent)
        .overlay {
            RoundedRectangle(cornerRadius: YapEditorialPalette.cardRadius, style: .continuous)
                .strokeBorder(YapEditorialPalette.accent.opacity(0.32), lineWidth: 0.6)
        }
    }

    /// Stops the meeting and opens the one that was just saved.
    private func stop() {
        let id = model.activeMeeting.map { YapMeetingLibrary.localID($0.id) }
        model.toggleMeetingRecording()
        if model.activeMeeting == nil, let id {
            path = [.meeting(id)]
        }
    }
}
