import SwiftUI
import YapCore
import YapSpaces

/// The Meetings tab. One navigation stack, and at its top a switch between its two halves:
///
///   Meetings    record one, alone or with contacts, and every meeting there is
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
                    .frame(width: 192)
                    .accessibilityIdentifier("meetings_segment_picker")
                }
            }
            .navigationDestination(for: YapMeetingsRoute.self) { route in
                switch route {
                case .live:
                    LiveMeetingView(path: $model.meetingsNavigation.path)
                case .together:
                    YapTableView(spaces: model.spaces, table: model.spaces.table, session: model.spaces.table.session)
                case .togetherRecord(let id):
                    YapTableRecordView(id: id, spaces: model.spaces, player: model.chats.player)
                case .meeting(let id):
                    MeetingDetailView(meetingID: id)
                        .environment(\.yapTakesLinkedPlace, true)
                        // A link can put another meeting in the place of this one: nothing typed
                        // or played here is taken along.
                        .id(id)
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
                    YapContactsView(yapper: model.yapper, people: model.people, autoSync: model.yapperSync)
                case .voices:
                    YapPeopleView(people: model.people)
                case .person(let id):
                    YapPersonView(people: model.people, personID: id)
                case .contact(let id):
                    YapYapperContactView(yapper: model.yapper, people: model.people, contactID: id)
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

    @State private var filter: YapMeetingLibraryFilter = .all
    @State private var renaming: YapMeetingLibraryEntry?
    @State private var titleDraft = ""
    @State private var deleting: YapMeetingLibraryEntry?
    /// Some of the recorder deck is still below the navigation bar.
    @State private var isDeckUnderBar = true
    /// With contacts, as they were kept. Not read from the model here: it speaks up with every sound at the table.
    @State private var together: [YapTableRecord] = []
    @State private var isChoosing = false
    /// Where the picker leads, once it is gone.
    @State private var way: YapMeetingContactsPicker.Way?
    @State private var removing: YapTableRecord?

    private static let space = "meetings-page"
    private static let top = "meetings-top"

    /// As it was said, and as it is saved.
    private var isLocked: Bool {
        model.settings.privacyLockEnabled || model.yapperLock.isLocked || model.spaces.isLocked || model.spaces.gate.isLocked
    }

    /// Meetings only: an Ambient moment is on the Ambient tab and in Vibes.
    private var meetings: [YapMeetingLibraryEntry] {
        library.entries.filter { !$0.isAmbient && !$0.isRecording }
    }

    /// What it asks, over the page. Apart from it: the compiler gives up on both in one.
    var body: some View {
        ScrollViewReader { scroller in
            // Somebody who joins from another page is to see how that goes.
            page.onReceive(model.spaces.cardIsWanted.receive(on: DispatchQueue.main)) { scroller.scrollTo(Self.top, anchor: .top) }
        }
        .onChange(of: isDeckUnderBar, initial: true) { _, isUnder in model.spaces.isCardOnScreen = isUnder }
        .onReceive(model.spaces.$contents) { if $0.tables != together { together = $0.tables } }
        .sheet(isPresented: $isChoosing, onDismiss: follow) {
            YapMeetingContactsPicker(spaces: model.spaces, chats: model.chats, yapper: model.yapper) { way = $0 }
        }
        .onChange(of: model.settings.privacyLockEnabled) { _, isLocked in
            if isLocked { (isChoosing, way, removing) = (false, nil, nil) }
        }
        .confirmationDialog(
            "Delete Meeting?", isPresented: isRemoving, titleVisibility: .visible,
            presenting: removing
        ) { table in
            Button("Delete Meeting", role: .destructive) { remove(table) }
        } message: { table in Text("“\(table.title)” is removed from this iPhone. The others keep theirs.") }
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

    private var page: some View {
        let all = meetings
        let shown = YapMeetingLibrary.filtered(all, filter: filter)
        // Kept on this iPhone, which wrote its part of them.
        let together: [YapTableRecord] = isLocked ? [] : self.together
        let shownTogether = filter == .all || filter == .recordedHere ? together : []
        let count = all.count + together.count
        let deck = model.deck
        return ScrollView {
            VStack(spacing: 0) {
                // Not in the lazy stack: taken out of it by a quick scroll, the deck could not
                // say that it had left, and the bar would stay the housing's over the list.
                YapMeetingsRecorderDeckView(path: $path, isOnScreen: isDeckUnderBar)
                    .id(Self.top)
                    .yapDeckPullDown(deck)
                    .onGeometryChange(for: Bool.self) { proxy in
                        proxy.frame(in: .named(Self.space)).maxY > 1
                    } action: { isUnder in
                        withAnimation(.easeInOut(duration: 0.18)) { isDeckUnderBar = isUnder }
                    }

                // Under the key that records alone, which asks nothing.
                YapMeetingsTogetherCard(spaces: model.spaces, chats: model.chats, yapper: model.yapper, choose: choose) { path = [.together] }
                    .padding(.horizontal, YapEditorialPalette.margin)
                    .padding(.top, 14)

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

                    header(count: count)
                        .padding(.top, 22)

                    if count == 0 {
                        emptyLibrary
                    } else if shown.isEmpty, shownTogether.isEmpty {
                        noMatches
                    } else {
                        ForEach(YapMeetingsDay.days(shown, shownTogether)) { day in
                            dayHeader(day)
                            ForEach(Array(day.rows.enumerated()), id: \.element.id) { index, one in
                                if index > 0 {
                                    YapHairline(faint: true)
                                        // Past the sleeve, so the covers stand in one column.
                                        .padding(.leading, 68)
                                }
                                switch one {
                                case .alone(let entry): row(entry)
                                case .together(let table): row(table)
                                }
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
        .coordinateSpace(.named(Self.space))
        .task { await model.nameRecentMeetings() }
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
                ToolbarItem(placement: .topBarTrailing) { searchButton }
            } else {
                ToolbarItem(placement: .topBarTrailing) { searchButton }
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
    }

    // MARK: With Contacts

    private var isRemoving: Binding<Bool> {
        Binding(get: { removing != nil && !isLocked }, set: { if !$0 { removing = nil } })
    }

    private func remove(_ table: YapTableRecord) { model.spaces.attempt { try $0.removeTable(table.id) } }

    /// The lock is read as it is saved: no name is shown before it has been.
    private func choose() {
        guard !model.yapperLock.isLocked else { return }
        isChoosing = true
    }

    private func follow() {
        defer { way = nil }
        switch way {
        case .identity: model.isSettingUpYapperID = true
        case .contacts: path.append(.people)
        case nil: break
        }
    }

    private func row(_ table: YapTableRecord) -> some View {
        NavigationLink(value: YapMeetingsRoute.togetherRecord(table.id)) { YapMeetingTogetherRow(table: table) }
            .buttonStyle(MeetingRowButtonStyle())
            .accessibilityIdentifier("meetings_row_together")
            .contextMenu {
                Button(role: .destructive) { removing = table } label: { Label("Delete", systemImage: "trash") }
            }
    }

    private var peopleButton: some View {
        Button {
            // Somebody without a Yapper ID is shown how to make one, until they say "Not Now". Anybody else, and
            // under the lock, gets Contacts: their own card, the people whose card they have, and the voices.
            let face = YapMeAvatar.face(
                isLocked: model.settings.privacyLockEnabled || model.yapper.isLocked, isRead: model.yapper.isRead,
                hasCard: model.yapper.snapshot.card != nil)
            if face == .nobody, !UserDefaults.standard.bool(forKey: YapYapperSetup.dismissedKey) {
                model.isSettingUpYapperID = true
            } else {
                path.append(.people)
            }
        } label: {
            YapMeAvatar(yapper: model.yapper, size: 28, isLocked: model.settings.privacyLockEnabled)
        }
        .accessibilityLabel("Contacts")
        .accessibilityIdentifier("meetings_people_button")
    }

    /// Looks in the meetings first. The sheet has everything else a chip away.
    private var searchButton: some View {
        YapGlobalSearchButton(scope: .meetings)
            .accessibilityIdentifier("meetings_search_button")
    }

    // MARK: Header & Filters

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

    private func dayHeader(_ day: YapMeetingsDay) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(day.label)
                .font(.yap(12, .semibold, relativeTo: .caption1, limit: 1.3))
                .foregroundStyle(.secondary)
            Text("\(day.rows.count)")
                .font(.yap(12, mono: true, relativeTo: .caption1, limit: 1.3))
                .foregroundStyle(.tertiary)
        }
        .padding(.top, 18)
        .padding(.bottom, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(day.label), \(VibeFormat.count(day.rows.count, "meeting"))")
        .accessibilityAddTraits(.isHeader)
    }

    // MARK: Rows

    @ViewBuilder
    private func row(_ entry: YapMeetingLibraryEntry) -> some View {
        if entry.isLocked {
            MeetingLibraryRow(entry: entry, isPrivacyLocked: true)
                .accessibilityIdentifier("meetings_row_locked")
        } else {
            NavigationLink(value: YapMeetingsRoute.meeting(entry.id)) {
                MeetingLibraryRow(entry: entry, isPrivacyLocked: model.settings.privacyLockEnabled)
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
            Text("No meeting fits this filter.")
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
            parts.append(entry.session?.sharedBy.map { "Shared by \($0)" } ?? (entry.source == .mac ? "From your Mac" : "Recorded on this iPhone"))
            if isPrivacyLocked { parts.append("What was said is hidden by Privacy Lock") }
        }
        return parts.joined(separator: ", ")
    }
}
