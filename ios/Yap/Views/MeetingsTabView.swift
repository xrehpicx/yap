import SwiftUI
import YapCore
import YapSemantics

/// The Meetings tab. One navigation stack, and at its top a switch between its two halves:
///
///   Meetings    record one, and every meeting there is: recorded here or sent by the Mac
///   Dictation   the microphone, what was dictated, and the notes
///
/// A meeting opens `MeetingDetailView`; the one being recorded opens `LiveMeetingView`. Notes
/// open on their wall (`NotesWallView`), and a note grows out of its place there.
struct MeetingsTabView: View {
    @EnvironmentObject private var model: YapAppModel
    @Namespace private var notePapers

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
                case .meetingTurn(let id, let turn):
                    MeetingDetailView(meetingID: id, focusTurn: turn)
                        // Another line of the same meeting is a page of its own.
                        .id(turn)
                case .notes:
                    NotesWallView(notes: model.notes, papers: notePapers) { id in
                        model.meetingsNavigation.path.append(.note(id))
                    }
                case .note(let id):
                    NotePageView(model: model, noteID: id)
                        .yapNoteZoom(from: id, in: notePapers)
                case .people:
                    YapPeopleView(people: model.people)
                case .person(let id):
                    YapPersonView(people: model.people, personID: id)
                case .syncHistory:
                    YapSyncHistoryView(people: model.people)
                }
            }
        }
        // Dictation is the root of the stack: it is never shown under a meeting. Under its own
        // notes it is, when a link asked for them.
        .onChange(of: model.meetingsSegment) { _, segment in
            if segment == .dictation, !model.meetingsNavigation.path.allSatisfy(\.isNotes) {
                model.meetingsNavigation.path = []
            }
        }
    }
}

// MARK: - Meetings

/// The meetings half: the recorder deck, a paired Mac's session, and the library.
private struct MeetingsLibraryView: View {
    @Binding var path: [YapMeetingsRoute]

    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var library: YapEditorialLibraryModel
    @ObservedObject private var semantics = YapSemanticSearchModel.shared

    @State private var query = ""
    @State private var isSearching = false
    @State private var filter: YapMeetingLibraryFilter = .all
    @State private var renaming: YapMeetingLibraryEntry?
    @State private var titleDraft = ""
    @State private var deleting: YapMeetingLibraryEntry?
    @FocusState private var searchFocused: Bool
    /// Some of the recorder deck is still below the navigation bar.
    @State private var isDeckUnderBar = true

    private static let page = "meetings-page"

    /// Meetings only: an Ambient moment is on the Ambient tab and in Vibes.
    private var meetings: [YapMeetingLibraryEntry] {
        library.entries.filter { !$0.isAmbient && !$0.isRecording }
    }

    var body: some View {
        let all = meetings
        let shown = YapMeetingLibrary.filtered(all, filter: filter, query: query)
        let related = related(in: all, besides: shown)
        let deck = model.deck
        ScrollView {
            VStack(spacing: 0) {
                // Not in the lazy stack: taken out of it by a quick scroll, the deck could not
                // say that it had left, and the bar would stay the housing's over the list.
                YapMeetingsRecorderDeckView(path: $path, isOnScreen: isDeckUnderBar)
                    .yapDeckPullDown(deck)
                    .onGeometryChange(for: Bool.self) { proxy in
                        proxy.frame(in: .named(Self.page)).maxY > 1
                    } action: { isUnder in
                        withAnimation(.easeInOut(duration: 0.18)) { isDeckUnderBar = isUnder }
                    }

                LazyVStack(alignment: .leading, spacing: 0) {
                    if let message = model.ambientStatusMessage {
                        Label(message, systemImage: "exclamationmark.triangle")
                            .font(.yap(13, relativeTo: .footnote))
                            .foregroundStyle(YapTheme.danger)
                            .padding(.top, 14)
                            .accessibilityIdentifier("meetings_status_message")
                    }

                    YapWhisperBriefCard()

                    YapSortReminderCard(people: model.people)

                    if let remote = model.remoteMacSession {
                        YapRemoteMacSessionCard(session: remote)
                            .padding(.top, 14)
                    }

                    header(count: all.count)
                        .padding(.top, 22)

                    if all.isEmpty {
                        emptyLibrary
                    } else if shown.isEmpty, related.isEmpty {
                        noMatches
                    } else {
                        ForEach(YapMeetingLibrary.days(shown)) { day in
                            dayHeader(day)
                            ForEach(Array(day.entries.enumerated()), id: \.element.id) { index, entry in
                                if index > 0 {
                                    YapHairline(faint: true)
                                        // Past the sleeve, so the covers stand in one column.
                                        .padding(.leading, 68)
                                }
                                row(entry)
                            }
                        }
                        if !related.isEmpty {
                            YapRelatedHeader()
                            ForEach(Array(related.enumerated()), id: \.element.entry.id) { index, match in
                                if index > 0 {
                                    YapHairline(faint: true)
                                        .padding(.leading, 68)
                                }
                                row(match.entry, relatedLine: match.line)
                            }
                        }
                    }
                }
                .padding(.horizontal, YapEditorialPalette.margin)
            }
        }
        .yapFloatingBarClearance()
        .refreshable {
            await Task { await model.sync.refreshVibes() }.value
        }
        .coordinateSpace(.named(Self.page))
        .task { await model.nameRecentMeetings() }
        .onChange(of: query) { _, words in semantics.search(.meetings, for: words) }
        .onChange(of: isSearching) { _, isOpen in
            if isOpen { semantics.warmUp(.meetings) }
        }
        .scrollDismissesKeyboard(.interactively)
        .yapEditorialCanvas()
        .yapDeckHeadBar(deck, isDeckUnderBar: isDeckUnderBar)
        .toolbar {
            // Two items here too, for the colour.
            if isDeckUnderBar {
                ToolbarItem(placement: .topBarLeading) { peopleButton }
            } else {
                ToolbarItem(placement: .topBarLeading) { peopleButton }
            }
            if isDeckUnderBar {
                ToolbarItem(placement: .topBarTrailing) { YapGlobalSearchButton() }
            } else {
                ToolbarItem(placement: .topBarTrailing) { YapGlobalSearchButton() }
            }
            #if DEBUG
            // Two items, for the bar to make a new button when it goes from the housing's to
            // the page's: the one it has keeps the colour it was first drawn in.
            if isDeckUnderBar {
                ToolbarItem(placement: .topBarTrailing) { debugMenu }
            } else {
                ToolbarItem(placement: .topBarTrailing) { debugMenu }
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
                // Saved as it was, it is theirs now, and no longer Yap's to replace.
                if let renaming, renaming.takesTitle(titleDraft) {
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

    /// The meetings about what is searched for that do not have the words, the closest first,
    /// each with the line that is. Only ones that are in the list as it is now.
    private func related(
        in all: [YapMeetingLibraryEntry], besides shown: [YapMeetingLibraryEntry]
    ) -> [(entry: YapMeetingLibraryEntry, line: String)] {
        let hits = semantics.hits(.meetings, for: query)
        guard !hits.isEmpty else { return [] }
        let open = Dictionary(
            YapMeetingLibrary.filtered(all, filter: filter).filter { !$0.isLocked }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return YapHybridSearch.related(to: shown.map(\.id), semantic: hits).compactMap { hit in
            open[hit.documentID].map { ($0, hit.text) }
        }
    }

    private var peopleButton: some View {
        Button { path.append(.people) } label: { Image(systemName: "person.crop.circle") }
            .accessibilityLabel("People & Voices")
            .accessibilityIdentifier("meetings_people_button")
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
    private func row(_ entry: YapMeetingLibraryEntry, relatedLine: String? = nil) -> some View {
        if entry.isLocked {
            MeetingLibraryRow(entry: entry, snippet: nil, isPrivacyLocked: true)
                .accessibilityIdentifier("meetings_row_locked")
        } else {
            NavigationLink(value: YapMeetingsRoute.meeting(entry.id)) {
                MeetingLibraryRow(
                    entry: entry,
                    snippet: relatedLine ?? YapMeetingLibrary.snippet(entry, for: query),
                    isPrivacyLocked: model.settings.privacyLockEnabled,
                    isRelated: relatedLine != nil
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
    /// Found by what it means: `snippet` is the line that is close, not one with the words.
    var isRelated = false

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
            if isRelated, let snippet { parts.append("Related: \(snippet)") }
        }
        return parts.joined(separator: ", ")
    }
}
