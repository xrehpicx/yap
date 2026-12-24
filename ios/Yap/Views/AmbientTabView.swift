import PhotosUI
import SwiftUI
import YapCore
import YapSearch
import YapSemantics

/// What a link asked of the Ambient tab: a photo to open, a moment an answer of Ask the Tape comes
/// from, and how many times the tab was asked for from its top (`YapTabNavigation.rootResetToken`).
private struct AmbientLinkRequest: Equatable {
    var destination: YapWidgetLink.Destination?
    var reset: Int
    var tape: YapTapeCitation?
}

/// The Ambient tab: what is being heard right now, one day of what was heard, and the keys.
/// Meetings is the first tab, and the one Yap opens on.
///
///   Console      what is going on and the newest of it, on the housing chosen in Settings
///                (`YapAmbientDeckView`)
///   Notes        why the microphone could not be taken, and the Mac the audio goes to
///   Journal      the day, as a timeline:
///     Crown      the day's cover washed across the top of it
///     Day        the sleeve with the date, the day's count, and a step to the day before
///                and after
///     A paired Mac's session, only while one is running
///     Filter     All · Bookmarked · Visuals
///     Scrubber   the day from left to right: moments, meetings, and now
///     Rail       moments, photos and meetings down a hairline, quiet stretches between
///                them, and why nothing was recorded where Yap knows ("On a call · 12 min")
///   Search       from the navigation bar: the field and what to look in, pinned at the top, and
///                under them what was found on every day, in place of the console and the journal
///   Dock         pinned over the tab bar: Mark, Camera, Listen, Catch-Up, Meeting
///                (`YapAmbientDockView`)
///
/// A meeting is recorded on the Meetings tab. Here it is one row that leads to it.
struct AmbientTabView: View {
    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var library: YapEditorialLibraryModel
    /// Photos taken in Yap. They sit on the rail between the moments.
    @ObservedObject private var visual = YapVisualCaptureService.shared
    @ObservedObject private var photoImport = YapLibraryImporter.shared
    @ObservedObject private var search = YapAppModel.shared.search
    /// What is typed in the search field, and what was found on every day.
    @ObservedObject private var timelineSearch = YapAppModel.shared.search.timeline

    @State private var filter: YapAmbientFilter = .all
    @State private var expanded: Set<String> = []
    @State private var isSearching = false
    @FocusState private var searchFocused: Bool
    @State private var isConfirmingClear = false
    #if DEBUG
    @State private var isConfirmingSample = false
    #endif
    /// The photo the Visual Notes widget was tapped on, or one tapped on the rail.
    @State private var openedPhoto: OpenedPhoto?
    /// A link, a text, a picture or a PDF that was shared into Yap.
    @State private var openedSaved: OpenedSaved?
    @State private var isPickingPhotos = false
    /// Every photo there is, on a page of its own.
    @State private var isShowingAllPhotos = false
    @StateObject private var selection = YapMomentSelection()
    @State private var toast: String?
    /// The line a search led to, while it is marked.
    @State private var foundTurn: UUID?
    @State private var revealing: Task<Void, Never>?
    /// How far down its day that line is.
    @State private var foundTurnY: CGFloat?
    /// The day a search or a link led to, which can be scrolled to its date however short it is.
    @State private var landedDay: String?
    @State private var dockHeight: CGFloat = 0
    /// Between the bars, and without the keyboard: read as the page is scrolled, not as a result is tapped.
    @State private var pageHeight: CGFloat = 0
    /// Without its lip. It changes with what is on the console, not as the page scrolls.
    @State private var deckHeight: CGFloat = 0

    /// The day the viewer goes through is settled as it opens: the photo it was opened on may be
    /// deleted in it, and the day is still there.
    private struct OpenedPhoto: Identifiable {
        let id: UUID
        /// Which thumbnail it grows out of.
        let group: String
        let day: String

        @MainActor init(id: UUID, group: String = "ambient") {
            self.id = id
            self.group = group
            day = YapVibesDates.dayKey(
                for: YapVisualCaptureService.shared.moment(id)?.capturedAt ?? Date(), calendar: .current
            )
        }
    }

    private struct OpenedSaved: Identifiable {
        let id: UUID
    }

    private var hasTimeline: Bool {
        !model.turns.isEmpty || !model.bookmarks.isEmpty || !visual.moments.isEmpty || !library.savedCards.isEmpty
    }

    /// Either says that it is on: the app's settings, or the saved ones, which count as locked when
    /// they cannot be read or do not agree. The photos and their text go by it, as what was shared
    /// does.
    private var isPrivacyLocked: Bool {
        model.settings.privacyLockEnabled || visual.isPrivacyLocked
    }

    /// The search has its own say: it is locked as well when the saved settings cannot be read.
    private var isSearchLocked: Bool { isPrivacyLocked || search.isLocked }
    private var isSearchShown: Bool { isSearching && !isSearchLocked }

    private var todayKey: String {
        YapVibesDates.dayKey(for: Date(), calendar: .current)
    }

    /// The day that is shown. None picked is today, so the tab moves on by itself at midnight.
    /// The timeline keeps the pick, and lets go of it the moment it no longer has that day:
    /// Privacy Lock takes away the days that had only gaps, for good, drawn in between or not.
    private var dayKey: String {
        library.ambient.selectedDay ?? todayKey
    }

    private var query: Binding<String> {
        Binding(get: { timelineSearch.query }, set: { search.searchTimeline(for: $0) })
    }

    var body: some View {
        // The pages are on the model's `ambientNavigation`, so a link to this tab can take them
        // off again (`YapAppModel.showAmbientTab`).
        NavigationStack(path: $model.ambientNavigation.path) {
            ScrollViewReader { scroller in
                timelinePage(scroller: scroller)
                    // `yap://ambient?section=visuals`, and `&id=` for one photo. Asked for
                    // again when this tab is first drawn: a link that launched Yap got here
                    // before the tab did. One handler for the link and for the tab being
                    // asked for from its top, so which comes first is never left to chance.
                    .onChange(of: AmbientLinkRequest(
                        destination: model.widgetDestination, reset: model.ambientNavigation.rootResetToken, tape: model.tapeDestination
                    ), initial: true) { before, request in
                        if let citation = request.tape, citation.kind == .moment {
                            model.tapeDestination = nil
                            openedPhoto = nil
                            openedSaved = nil
                            guard !isPrivacyLocked else { return }
                            // The day it is a row of, which for words said after midnight is the one before.
                            let day = library.ambient.dayKey(ofItem: citation.documentID)
                                ?? YapVibesDates.dayKey(for: citation.at, calendar: .current)
                            show(YapAmbientReveal(day: day, itemID: citation.documentID, turnID: citation.turnID), scroller: scroller)
                            return
                        }
                        guard case .visualNotes(let id) = request.destination else {
                            // `yap://ambient`: the timeline, not a photo opened earlier.
                            if request.reset != before.reset {
                                openedPhoto = nil
                                openedSaved = nil
                                isShowingAllPhotos = false
                            }
                            return
                        }
                        model.widgetDestination = nil
                        open(photo: id, scroller: scroller)
                    }
                    // `yap://moment/<uuid>`, for something that was heard. As with a photo, it may
                    // have been asked for before this tab was drawn.
                    .task(id: model.linkedMoment) {
                        guard let moment = model.linkedMoment else { return }
                        model.linkedMoment = nil
                        if !model.isPrivacyLockOnOrUnknown { show(day: moment.day, itemID: moment.itemID, scroller: scroller) }
                    }
            }
            // A link that leads to another tab is not left behind the photo one opened.
            .onChange(of: model.selectedTab) { _, tab in
                if tab != .ambient {
                    openedPhoto = nil
                    openedSaved = nil
                    selection.end()
                }
            }
            .yapMediaViewer(photoRequest, model: model)
            .navigationDestination(isPresented: $isShowingAllPhotos) {
                YapMomentGalleryView()
            }
            .sheet(item: $openedSaved) { saved in
                YapSavedMomentDetailView(itemID: saved.id)
                    .environmentObject(model)
                    .environmentObject(library)
            }
            .navigationDestination(for: VibeRoute.self) { route in
                switch route {
                case .day(let date):
                    VibeDayDetailView(vibes: model.vibes, date: date)
                case .meeting(let id):
                    MeetingDetailView(meetingID: id)
                case .allDays:
                    VibeAllDaysView(vibes: model.vibes)
                case .allMeetings:
                    VibeAllMeetingsView(vibes: model.vibes)
                case .pairMac:
                    MacSyncView()
                case .rhythm:
                    VibeRhythmDetailView(vibes: model.vibes)
                }
            }
        }
    }

    /// The viewer goes through the day of the photo it was opened on.
    private var photoRequest: Binding<YapMediaViewerRequest?> {
        Binding(
            get: {
                openedPhoto.map { YapMediaViewerRequest(id: $0.id, scope: .day($0.day), sourceGroup: $0.group) }
            },
            set: { if $0 == nil { openedPhoto = nil } }
        )
    }

    /// Shows the photo a widget's link named. One that has been deleted since the widget
    /// was drawn, or none, brings the timeline to its newest photo.
    private func open(photo id: UUID?, scroller: ScrollViewProxy) {
        if let moment = visual.moment(id) {
            openedPhoto = OpenedPhoto(id: moment.id)
            return
        }
        openedPhoto = nil
        if let newest = visual.moments.first {
            // The day it was taken on, with nothing filtered away from it.
            endSearch()
            filter = .all
            let day = YapVibesDates.dayKey(for: newest.capturedAt, calendar: .current)
            select(day: day)
            landedDay = day
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(120))
                withAnimation {
                    scroller.scrollTo(YapAmbientTimelineItem.visual(newest).id, anchor: .top)
                }
            }
        }
    }

    private func select(day key: String) {
        library.selectAmbientDay(key == todayKey ? nil : key)
    }

    // MARK: - Page

    /// Where the timeline begins, under the console.
    private static let timelineAnchor = "ambient-timeline"
    /// The first of what was found.
    private static let searchAnchor = "ambient-search"
    private static let deckAnchor = "ambient-deck"

    private func timelinePage(scroller: ScrollViewProxy) -> some View {
        let dayKey = self.dayKey
        let day = library.ambient.day(dayKey)
        let vibesDay = model.vibes.snapshot.days.first { $0.date == dayKey }
        let deck = model.deck
        return GeometryReader { viewport in
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if isSearchShown {
                    searchPage
                        .id(Self.searchAnchor)
                } else {
                    // Edge to edge, and only as tall as what it says: the day begins under it.
                    YapAmbientDeckView(
                        onOpenVisual: { openedPhoto = OpenedPhoto(id: $0.id, group: "deck") },
                        onToast: show,
                        onHeight: { deckHeight = $0 }
                    )
                    .yapDeckPullDown(deck)
                    .padding(.horizontal, -YapEditorialPalette.margin)
                    .padding(.top, -4)
                    // Over the page it stands on, so its shadow falls on what comes next.
                    .zIndex(1)
                    .id(Self.deckAnchor)

                    captureNotes

                    LazyVStack(alignment: .leading, spacing: 0) {
                        AmbientDayHeader(
                            dayKey: dayKey,
                            todayKey: todayKey,
                            day: day,
                            vibesDay: vibesDay,
                            isPrivacyLocked: isPrivacyLocked,
                            earlier: library.ambient.day(before: dayKey, today: todayKey),
                            later: library.ambient.day(after: dayKey, today: todayKey),
                            onSelect: { key in
                                withAnimation(.snappy(duration: 0.22)) {
                                    select(day: key)
                                    expanded = []
                                }
                            },
                            onOpenVibes: vibesDay == nil ? nil : { model.ambientNavigation.path.append(.day(dayKey)) }
                        )
                        .padding(.top, 14)
                        // The day's cover, washed across the top of its timeline. It rises out of
                        // the canvas under the deck, and has no edge of its own against it.
                        .background(alignment: .top) {
                            YapCoverCrownBackdrop(
                                seed: dayKey,
                                reference: vibesDay?.artwork,
                                palette: vibesDay?.displayPalette,
                                localCoverFilename: vibesDay?.localCoverFilename,
                                height: 300,
                                risesFromCanvas: true
                            )
                            .padding(.horizontal, -YapEditorialPalette.margin - 8)
                            .allowsHitTesting(false)
                        }
                        .id(Self.timelineAnchor)

                        // Not for the Mac that is on the deck already. A tap puts it there.
                        if let remote = model.remoteMacSession, remote.macID != model.ambientDeckDevice.macID {
                            YapRemoteMacSessionCard(session: remote)
                                .contentShape(Rectangle())
                                .onTapGesture { showOnDeck(remote.macID, scroller: scroller) }
                                .accessibilityAction(named: "Show on Deck") { showOnDeck(remote.macID, scroller: scroller) }
                                .padding(.top, 14)
                        }

                        filterBar(day)
                            .padding(.top, 10)

                        let isLive = dayKey == todayKey && model.isAmbientListening
                        // One or two things are a glance down the rail. It takes a few for the
                        // strip to say more than they do.
                        if isLive || day.items.filter({ !$0.isQuiet }).count >= 3 {
                            AmbientDayScrubber(
                                dayKey: dayKey,
                                items: day.items,
                                isLive: isLive,
                                accent: scrubberAccent(vibesDay)
                            ) { id in
                                withAnimation(.snappy(duration: 0.3)) {
                                    filter = .all
                                    scroller.scrollTo(id, anchor: .top)
                                }
                            }
                            .frame(height: AmbientDayScrubber.height)
                            .padding(.top, 8)
                        }

                        if isPrivacyLocked, day.hasWords {
                            lockBanner
                                .padding(.top, 14)
                        }

                        let isWall = filter == .visuals && !isPrivacyLocked
                        let wall = isWall ? visual.moments(onDay: dayKey, calendar: .current) : []
                        if !wall.isEmpty {
                            visualsHeader
                            YapMomentDayGrid(moments: wall, selection: selection) { openedPhoto = OpenedPhoto(id: $0.id) }
                                .yapFollowsViewer { scroller.scrollTo("grid-\($0)", anchor: .top) }
                        }
                        // The pictures shared into Yap follow the ones taken in it.
                        let rows = library.ambient.rows(on: dayKey, filter: filter).filter { !isWall || !$0.isTakenInYap }
                        // A day with nothing but gaps is still an empty one. They say why, under it.
                        if wall.isEmpty, rows.allSatisfy(\.isAside), filter != .activity || rows.isEmpty {
                            emptyState(day)
                        }
                        if !rows.isEmpty {
                            rail(rows, on: dayKey, palette: vibesDay?.displayPalette)
                                .padding(.top, 12)
                                .yapFollowsViewer { id in
                                    if let moment = visual.moment(id) { scroller.scrollTo(YapAmbientTimelineItem.visual(moment).id, anchor: .top) }
                                }
                        }
                        if isWall, !visual.moments.isEmpty {
                            YapAllPhotosRow(count: visual.moments.count) { isShowingAllPhotos = true }
                                .padding(.top, 6)
                        }
                    }
                    // A day that is shorter than the page could not be scrolled to its date: a cut-off
                    // piece of the console would stay over it.
                    .frame(minHeight: landedDay == dayKey ? max(0, viewport.size.height - dockHeight - 20) : nil, alignment: .top)
                    .coordinateSpace(.named(YapFoundTurnPlaceKey.day))
                    .onPreferenceChange(YapFoundTurnPlaceKey.self) { foundTurnY = $0 }
                }
            }
            .padding(.horizontal, YapEditorialPalette.margin)
            .padding(.top, 4)
        }
        .yapFloatingBarClearance()
        .scrollDismissesKeyboard(.interactively)
        // Here whatever is scrolled under it: what is looked for, where, and the ways out.
        .safeAreaInset(edge: .top, spacing: 0) {
            if isSearchShown { searchBar(scroller: scroller) }
        }
        // Another search starts at its first result.
        .onChange(of: [timelineSearch.words, timelineSearch.scope.rawValue]) { _, _ in
            if isSearchShown { scroller.scrollTo(Self.searchAnchor, anchor: .top) }
        }
        // Before the bars: the housing goes on from the dock under the tab bar.
        .safeAreaInset(edge: .bottom, spacing: 0) { dock }
        // The navigation bar is the housing's only while the housing is under it. The tab
        // bar always has the dock over it.
        .yapDeckScrollBars(deck, holdsTop: isSearchShown, viewport: viewport.size.height, deckHeight: deckHeight, holdsTabBar: true)
        // What was found, here or in the search of everything.
        .task(id: model.ambientReveal) {
            guard let reveal = model.ambientReveal else { return }
            model.ambientReveal = nil
            show(reveal, scroller: scroller)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pageHeight = $0 }
        }
        .background {
            YapEditorialPalette.canvas.ignoresSafeArea()
        }
        .navigationTitle("Ambient")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // The one magnifying glass. While it is searching, the field has it.
            if !isSearching, !isSearchLocked {
                ToolbarItem(placement: .topBarTrailing) { searchButton(scroller: scroller) }
            }
            ToolbarItem(placement: .topBarTrailing) {
                importButton
            }
            ToolbarItem(placement: .topBarTrailing) {
                moreMenu
            }
        }
        .yapLibraryPicker(isPresented: $isPickingPhotos, onPicked: bringIn)
        // What the lock hides is not searched either.
        .onChange(of: isSearchLocked) { _, locked in
            if locked { endSearch() }
            if locked { selection.end() }
        }
        .onChange(of: filter) { _, _ in selection.end() }
        .onChange(of: dayKey) { _, _ in selection.end() }
        // Its tab goes with the last of it, as it does with the lock.
        .onChange(of: showsActivity) { _, shows in
            if !shows, filter == .activity { filter = .all }
        }
        .sheet(isPresented: $model.isShowingCatchUpSheet) {
            QuickCatchUpSheetView()
                .environmentObject(model)
                .presentationDetents([.medium, .large])
        }
    }

    /// The moments on the scrubber are the day's own accent when the day has a cover, and
    /// the caret orange when it has none.
    private func scrubberAccent(_ day: YapVibesDay?) -> Color {
        guard let day, day.artwork != nil || day.localCoverFilename != nil, let palette = day.palette else {
            return YapEditorialPalette.accent
        }
        return palette.accent.color
    }

    /// Turns the deck to a paired Mac and brings it back into view.
    private func showOnDeck(_ macID: UUID, scroller: ScrollViewProxy) {
        guard model.pairedMacStatuses.contains(where: { $0.macID == macID }) else { return }
        YapHaptics.light()
        withAnimation(.snappy(duration: 0.35)) {
            model.showOnAmbientDeck(.pairedMac(macID))
            scroller.scrollTo(Self.deckAnchor, anchor: .top)
        }
    }

    private func show(_ message: String) {
        toast = message
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            if toast == message { toast = nil }
        }
    }

    // MARK: - Dock

    /// The keys, and just over them what one of them did. While something is typed into the
    /// search field the keyboard is where they were, and they are not stacked on top of it.
    private var dock: some View {
        VStack(spacing: 0) {
            if !searchFocused {
                YapAmbientDockView(onToast: show)
            }
        }
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { dockHeight = $0 }
        .overlay(alignment: .top) {
            // No height of its own at the dock's top edge, so it stands on it.
            VStack(spacing: 0) {
                if selection.isActive {
                    YapMomentSelectionBar(selection: selection)
                        .fixedSize()
                        .padding(.bottom, 10)
                        .transition(.opacity)
                }
                if let toast = toast ?? selection.toast {
                    YapEditorialToast(message: toast)
                        .fixedSize()
                        .padding(.bottom, 10)
                        .transition(.opacity.combined(with: .offset(y: 8)))
                }
            }
            .frame(height: 0, alignment: .bottom)
        }
        .animation(.snappy(duration: 0.2), value: toast)
        .animation(.snappy(duration: 0.2), value: selection.toast)
        .animation(.snappy(duration: 0.2), value: selection.isActive)
    }

    // MARK: - Status

    /// What Yap is doing, which decides what the bar says and offers.
    private enum CaptureState: Equatable {
        case idle
        case ambient
        case meeting
    }

    private var captureState: CaptureState {
        if model.activeMeeting != nil { return .meeting }
        return model.isAmbientListening ? .ambient : .idle
    }

    /// Directly under the console, where they are seen without scrolling: why the microphone
    /// could not be taken, and that the audio goes to a paired Mac, when it does.
    @ViewBuilder
    private var captureNotes: some View {
        YapGhostPill(ghost: model.ghost)
        if model.ambientStatusMessage != nil || streamingLine != nil || model.isGhostPaused {
            VStack(alignment: .leading, spacing: 8) {
                if model.isGhostPaused {
                    YapGhostPausedBanner(isMeeting: model.activeMeeting != nil)
                }
                if let message = model.ambientStatusMessage {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.yap(13, relativeTo: .footnote))
                        .foregroundStyle(YapTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("ambient_status_message")
                }
                if let streamingLine {
                    Text(streamingLine)
                        .font(.yap(12, relativeTo: .caption1))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 14)
        }
    }

    /// Where the audio goes, when it leaves this iPhone. While it stays here there is
    /// nothing to say.
    ///
    /// It says what is true of the connection: straight to the paired Mac, over the user's
    /// own network. Yap Sync is plain HTTP with a pairing token on the local network (it is
    /// only encrypted where Tailscale carries it), so this does not call it encrypted.
    private var streamingLine: String? {
        model.ambientStreamingMacName.map { mac in
            "Streaming live audio straight to \(mac) over your own network. Falls back to this iPhone if it goes offline."
        }
    }

    // MARK: - Search

    private func searchButton(scroller: ScrollViewProxy) -> some View {
        Button {
            YapHaptics.light()
            beginSearch(scroller: scroller)
        } label: {
            Image(systemName: "magnifyingglass")
        }
        .accessibilityLabel("Search Every Day")
        .accessibilityIdentifier("ambient_search_button")
    }

    /// What is looked for and where, pinned over what was found.
    private func searchBar(scroller: ScrollViewProxy) -> some View {
        VStack(spacing: 0) {
            YapEditorialSearchField(
                prompt: "Search every day",
                text: query,
                isFocused: $searchFocused,
                onCancel: {
                    endSearch()
                    scroller.scrollTo(Self.deckAnchor, anchor: .top)
                }
            )
            .accessibilityIdentifier("ambient_search_field")
            .padding(.horizontal, YapEditorialPalette.margin)
            .padding(.top, 12)
            YapSearchScopeStrip(scopes: YapSearchScope.timeline, board: timelineSearch)
        }
        .background(YapEditorialPalette.canvas)
        .overlay(alignment: .bottom) { YapHairline() }
    }

    private func beginSearch(scroller: ScrollViewProxy) {
        // Read again here: the settings may say so before the app does.
        guard search.mayShow else { return YapVisualCaptureService.shared.refreshPrivacyLock() }
        stopRevealing()
        landedDay = nil
        isSearching = true
        search.prepare()
        Task { @MainActor in
            // The field has to be there to be typed into.
            try? await Task.sleep(for: .milliseconds(50))
            guard isSearchShown else { return }
            scroller.scrollTo(Self.searchAnchor, anchor: .top)
            searchFocused = true
        }
    }

    private func endSearch() {
        stopRevealing()
        search.searchTimeline(for: "")
        timelineSearch.clear()
        searchFocused = false
        isSearching = false
    }

    private func stopRevealing() {
        revealing?.cancel()
        revealing = nil
        foundTurn = nil
    }

    // MARK: - Filter

    /// "All   Bookmarked 3   Visuals 2" over a rule the chosen word sits on, and at the end of it
    /// Subtitles, which have nothing to translate with Privacy Lock on.
    private func filterBar(_ day: YapAmbientDay) -> some View {
        HStack(spacing: 20) {
            // Four of them do not fit on a small iPhone.
            ScrollViewReader { tabs in
                ScrollView(.horizontal) {
                    filterTabs(day)
                }
                .scrollIndicators(.never)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .onChange(of: filter) { _, chosen in
                    withAnimation(.snappy(duration: 0.2)) { tabs.scrollTo(chosen) }
                }
            }
            if hasTimeline, !isSearchLocked, YapAppleOfflineTranslator.isSupported {
                YapSubtitleToggle()
                    // The glyph, not its 36 pt, is what lines up with the page's margin.
                    .padding(.trailing, -8)
                    .frame(minHeight: 44)
            }
        }
        .overlay(alignment: .bottom) { YapHairline() }
    }

    /// Only when Trace has something to show, and so never under Privacy Lock.
    private var showsActivity: Bool { library.ambient.hasTrace }

    private func filterTabs(_ day: YapAmbientDay) -> some View {
        HStack(spacing: 20) {
            AmbientFilterTab(title: "All", selected: filter == .all) {
                withAnimation(.snappy(duration: 0.2)) { filter = .all }
            }
            .accessibilityIdentifier("ambient_filter_all")
            .id(YapAmbientFilter.all)
            AmbientFilterTab(title: "Bookmarked", count: day.bookmarkedCount, selected: filter == .bookmarked) {
                withAnimation(.snappy(duration: 0.2)) { filter = .bookmarked }
            }
            .accessibilityIdentifier("ambient_filter_bookmarked")
            AmbientFilterTab(title: "Visuals", count: day.visualCount, selected: filter == .visuals) {
                withAnimation(.snappy(duration: 0.2)) { filter = .visuals }
            }
            .accessibilityIdentifier("ambient_filter_visuals")
            if showsActivity {
                AmbientFilterTab(
                    title: "Activity", count: library.ambient.activityCount(on: day.key), selected: filter == .activity
                ) {
                    withAnimation(.snappy(duration: 0.2)) { filter = .activity }
                }
                .accessibilityIdentifier("ambient_filter_activity")
                .id(YapAmbientFilter.activity)
            }
        }
    }

    /// How many are selected, and the way in and out of selecting.
    private var visualsHeader: some View {
        HStack {
            Text(selection.isActive ? (selection.ids.isEmpty ? "Select Items" : "\(selection.ids.count) Selected") : "")
                .font(.yap(14, .semibold, relativeTo: .subheadline))
                .foregroundStyle(YapEditorialPalette.ink)
            Spacer(minLength: 0)
            Button(selection.isActive ? "Cancel" : "Select") {
                selection.isActive ? selection.end() : selection.begin()
            }
            .font(.yap(14, .medium, relativeTo: .subheadline))
            .foregroundStyle(YapEditorialPalette.ink)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .buttonStyle(.plain)
            .accessibilityIdentifier("ambient_visual_select")
        }
    }

    // MARK: - Privacy Lock

    /// Said once, over the rail, with the way out of it. The rows under it only say that they
    /// are locked.
    private var lockBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.fill")
                .font(.yap(13, .semibold, relativeTo: .footnote, limit: 1.2))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Hidden by Privacy Lock")
                .font(.yap(14, .medium, relativeTo: .subheadline))
                .foregroundStyle(YapEditorialPalette.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
            YapAmbientUnlockMenu {
                HStack(spacing: 4) {
                    Text("Unlock")
                    Image(systemName: "chevron.up.chevron.down").imageScale(.small)
                }
                .font(.yap(13, .medium, relativeTo: .footnote, limit: 1.25))
                .foregroundStyle(YapEditorialPalette.ink)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
        }
        .padding(.horizontal, 12)
        .background(YapEditorialPalette.stage, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ambient_lock_banner")
    }

    // MARK: - Rail

    private func rail(_ rows: [YapAmbientTimelineRow], on day: String, palette: YapVibesPalette?) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                // One view a row whichever kind it is, so the lazy stack can count its rows
                // without building them.
                VStack(alignment: .leading, spacing: 0) {
                    switch row {
                    case .item(let item):
                        railRow(item, context: library.ambient.context(of: item.id, on: day), palette: palette)
                    case .gap(let gap): AmbientRailGapRow(gap: gap)
                    case .trace(let row): AmbientTraceRowView(row: row)
                    }
                }
                .id(row.id)
            }
        }
        // The rail itself: one hairline down the whole day, behind every row's mark.
        .background(alignment: .topLeading) {
            Rectangle()
                .fill(YapEditorialPalette.hairline)
                .frame(width: 0.5)
                .padding(.leading, AmbientRailMetrics.railX)
                .accessibilityHidden(true)
        }
        .environment(\.yapFoundTurn, foundTurn)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ambient_rail")
    }

    private func railRow(_ item: YapAmbientTimelineItem, context: String?, palette: YapVibesPalette?) -> some View {
        AmbientRailRow(
            item: item,
            isExpanded: expanded.contains(item.id),
            isPrivacyLocked: isPrivacyLocked,
            wash: palette?.dominant.color,
            context: context,
            onToggle: {
                withAnimation(.snappy(duration: 0.24)) {
                    if expanded.contains(item.id) {
                        expanded.remove(item.id)
                    } else {
                        expanded.insert(item.id)
                    }
                }
            },
            onOpenPhoto: { openedPhoto = OpenedPhoto(id: $0.id) },
            onOpenSaved: { openedSaved = OpenedSaved(id: $0.id) },
            onOpenMeeting: { meeting in
                if meeting.isRecording {
                    model.showMeetingsTab(.meetings, route: .live)
                } else {
                    model.ambientNavigation.path.append(.meeting(meeting.id))
                }
            },
            onToast: show
        )
    }

    private var searchPage: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            if !isPrivacyLocked, !timelineSearch.words.isEmpty {
                YapAskTheTapeRow(question: timelineSearch.words)
                    .padding(.bottom, 8)
            }
            if !timelineSearch.isAsking {
                YapSearchNote(
                    title: "Find Any Moment",
                    detail: "Everything Ambient heard, your meetings and photos, on every day this iPhone keeps.")
            } else {
                searchResults()
            }
        }
    }

    /// Every line said, photo and meeting that has the words, on every day, newest first.
    @ViewBuilder
    private func searchResults() -> some View {
        let related = isPrivacyLocked || ![.all, .ambient, .thisDay].contains(timelineSearch.scope) ? [] : search.relatedMoments
        if timelineSearch.isUnavailable {
            YapSearchNote(title: "Search Isn’t Ready", detail: "Yap is still putting its index together. Try again in a moment.")
        } else if let results = timelineSearch.results {
            if results.isEmpty, related.isEmpty {
                if timelineSearch.isAnswered {
                    YapSearchNote(
                        title: timelineSearch.words.isEmpty ? "Nothing Yet" : "No Matches",
                        detail: timelineSearch.words.isEmpty ? YapSearchNote.nothingWhileLocked : timelineSearch.scope == .thisDay
                            ? "Nothing on this day matches “\(timelineSearch.words)”."
                            : "Nothing heard or photographed matches “\(timelineSearch.words)”.")
                        .accessibilityIdentifier("ambient_search_empty")
                }
            } else {
                ForEach(results.days) { day in
                    YapSearchHeader(title: YapMeetingLibrary.dayLabel(day.day))
                    ForEach(day.hits) { hit in
                        YapSearchHitRow(hit: hit) {
                            YapHaptics.light()
                            searchFocused = false
                            model.jumpToSearchHit(hit)
                        }
                    }
                }
                if results.isCut {
                    Text("These are the newest \(results.hits.count). Type more to find older ones.")
                        .font(.yap(13, relativeTo: .footnote))
                        .foregroundStyle(.secondary)
                        .padding(.top, 14)
                        .accessibilityIdentifier("ambient_search_cut")
                }
                if !related.isEmpty {
                    YapRelatedHeader()
                    ForEach(related) { moment in
                        YapRelatedMomentRow(moment: moment) {
                            model.ambientReveal = YapAmbientReveal(
                                day: moment.day, itemID: moment.itemID, turnID: moment.turnID.flatMap(UUID.init(uuidString:)))
                        }
                    }
                }
            }
        }
    }

    /// Read again from the saved settings each time: Privacy Lock may have come on since the tap.
    private var canShowFound: Bool { search.mayShow && !model.isPrivacyLockOnOrUnknown }

    /// Shows what a Spotlight moment link led to: its day, with the moment expanded and scrolled into view.
    private func show(day: String, itemID: String, scroller: ScrollViewProxy) {
        endSearch()
        guard canShowFound else { return YapVisualCaptureService.shared.refreshPrivacyLock() }
        filter = .all
        select(day: day)
        landedDay = day
        expanded.insert(itemID)
        revealing = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, canShowFound else { return }
            withAnimation { scroller.scrollTo(itemID, anchor: .top) }
        }
    }

    /// Shows what a search led to: its day, with the moment it is in open at that very line.
    private func show(_ reveal: YapAmbientReveal, scroller: ScrollViewProxy) {
        endSearch()
        guard canShowFound else { return YapVisualCaptureService.shared.refreshPrivacyLock() }
        filter = .all
        select(day: reveal.day)
        landedDay = reveal.day
        if let item = reveal.itemID, reveal.turnID != nil { expanded.insert(item) }
        foundTurn = reveal.turnID
        revealing = Task { @MainActor in
            // The day has to be laid out before it can be scrolled, and the moment opened.
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, canShowFound else { return }
            // A line that is said early in its day is shown from the date down. SwiftUI goes back to where
            // it was sent last when the page changes, so it is not sent to the moment on the way there.
            let isLine = reveal.turnID != nil
            scroller.scrollTo(isLine ? Self.timelineAnchor : reveal.itemID ?? Self.timelineAnchor, anchor: .top)
            switch reveal.opening {
            case .photo(let id)?: openedPhoto = OpenedPhoto(id: id)
            case .saved(let id)?: openedSaved = OpenedSaved(id: id)
            case nil: break
            }
            guard let turn = reveal.turnID else { return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, canShowFound else { return }
            // In the middle, but only from below it: from above, the console would come down with it.
            if foundTurnY.map({ $0 > (pageHeight - dockHeight) / 2 }) ?? true {
                // Far down the day its moment is not laid out yet, and the line is not there to go to.
                if foundTurnY == nil, let item = reveal.itemID {
                    scroller.scrollTo(item, anchor: .top)
                    try? await Task.sleep(for: .milliseconds(100))
                    guard !Task.isCancelled, canShowFound else { return }
                }
                withAnimation(.snappy(duration: 0.3)) { scroller.scrollTo(turn, anchor: .center) }
            }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.6)) { foundTurn = nil }
        }
    }

    // MARK: - Empty

    private var isCapturing: Bool {
        model.isAmbientListening || model.activeMeeting != nil
    }

    /// Whoever or whatever paused it: somebody's Ghost Mode, the Pause button, a call.
    private var isCapturePaused: Bool {
        isCapturing && (model.isAmbientPaused || (model.activeMeeting != nil && model.isMeetingPaused))
    }

    @ViewBuilder
    private func emptyState(_ day: YapAmbientDay) -> some View {
        VStack(spacing: 8) {
            if filter == .activity {
                Text("No Activity")
                    .font(.yap(16, .semibold, relativeTo: .headline))
                Text("Nothing was noted on this day.")
                    .font(.yap(14, relativeTo: .subheadline))
                    .foregroundStyle(.secondary)
            } else if !day.isEmpty {
                // The day has something; the filter shows none of it.
                Text(filter == .bookmarked ? "No Bookmarks" : "No Photos")
                    .font(.yap(16, .semibold, relativeTo: .headline))
                Text(filter == .bookmarked
                    ? "Tap Mark while Yap is listening, or Bookmark on a moment."
                    : "Snap a whiteboard or a slide and it sits here in the day.")
                    .font(.yap(14, relativeTo: .subheadline))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else if dayKey == todayKey {
                Text(isCapturePaused ? "Paused" : isCapturing ? "Listening" : "Nothing Saved Yet Today")
                    .font(.yap(17, .semibold, relativeTo: .headline))
                Text(isCapturePaused ? "Nothing is recorded while paused." : isCapturing
                    ? "What's said shows up here, a moment at a time."
                    : "Tap Listen and leave the iPhone out. Yap keeps what is said as moments you can come back to.")
                    .font(.yap(14, relativeTo: .subheadline))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                #if DEBUG
                if !hasTimeline {
                    Button("Load Sample Day") {
                        model.seedSampleConversation()
                    }
                    .buttonStyle(YapMatteButtonStyle())
                    .padding(.top, 8)
                    .accessibilityIdentifier("ambient_empty_load_sample")
                }
                #endif
            } else {
                Text("Nothing Saved")
                    .font(.yap(17, .semibold, relativeTo: .headline))
                Text("Nothing was heard or photographed on this day.")
                    .font(.yap(14, relativeTo: .subheadline))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.top, 48)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ambient_empty_state")
    }

    // MARK: - Photos From the Library

    private var importButton: some View {
        Button {
            isPickingPhotos = true
        } label: {
            Image(systemName: "photo.badge.plus")
        }
        .disabled(photoImport.isImporting)
        .accessibilityLabel("Import Photos")
        .accessibilityHint("Adds photos from your library to Ambient")
        .accessibilityIdentifier("ambient_import_photos")
    }

    /// Up to five photos, each in the timeline as soon as it has been read. They are filed under
    /// now, when they were added: iOS does not say when they were taken.
    private func bringIn(_ picked: [PhotosPickerItem]) {
        Task { @MainActor in
            let outcome = await photoImport.bringIn(picked).outcome
            if outcome.isComplete { YapHaptics.success() } else { YapHaptics.warning() }
            show(outcome.message)
            AccessibilityNotification.Announcement(outcome.message).post()
        }
    }

    // MARK: - More

    private var moreMenu: some View {
        Menu {
            if captureState != .meeting {
                // Ambient Listening, if on, carries on underneath: nothing is interrupted.
                Button {
                    YapHaptics.medium()
                    if model.startMeeting(titled: "") {
                        model.showMeetingsTab(.meetings, route: .live)
                    }
                } label: {
                    Label(captureState == .ambient ? "Promote to Meeting" : "Record Meeting", systemImage: "record.circle")
                }
                .accessibilityIdentifier("meeting_toggle_button")
            }
            if dayKey != todayKey {
                Button {
                    withAnimation(.snappy(duration: 0.22)) { library.selectAmbientDay(nil) }
                } label: {
                    Label("Go to Today", systemImage: "calendar")
                }
            }
            if hasTimeline, !isPrivacyLocked, YapAskTheTapeRow.isOffered {
                Button {
                    YapAskTheTapeService.shared.present()
                } label: {
                    Label("Ask the Tape", systemImage: "text.magnifyingglass")
                }
                .accessibilityIdentifier("ambient_ask_the_tape")
            }
            Section {
                Toggle(isOn: Binding(
                    get: { isPrivacyLocked },
                    set: { model.setPrivacyLockEnabled($0) }
                )) {
                    Label("Privacy Lock", systemImage: "lock")
                }
                // The menu's own check mark. The app's switch style is no use in a menu.
                .toggleStyle(.automatic)
                .accessibilityIdentifier("ambient_privacy_lock_toggle")
                Button {
                    model.openSettings(.ambient)
                } label: {
                    Label("Ambient Settings", systemImage: "gearshape")
                }
                .accessibilityIdentifier("ambient_open_settings")
            }
            #if DEBUG
            // Debug builds only. It replaces the timeline, so it asks first when there is one.
            Button {
                if hasTimeline {
                    isConfirmingSample = true
                } else {
                    model.seedSampleConversation()
                }
            } label: {
                Label("Load Sample Moments & Meetings", systemImage: "text.bubble")
            }
            // Debug builds only: the card a paired Mac's session shows, to look at.
            Button {
                model.setSampleRemoteMacSession(model.remoteMacSession == nil ? .debugSample : nil)
            } label: {
                Label(
                    model.remoteMacSession == nil ? "Show Sample Mac Session" : "Hide Sample Mac Session",
                    systemImage: "desktopcomputer"
                )
            }
            #endif
            if hasTimeline || library.ambient.hasGaps {
                // On its own, away from what is tapped every day.
                Section {
                    Button(role: .destructive) {
                        isConfirmingClear = true
                    } label: {
                        Label("Clear Timeline", systemImage: "trash")
                    }
                }
            }
        } label: {
            // The toolbar draws its own circle around the item.
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("More")
        .accessibilityIdentifier("ambient_more_menu")
        .confirmationDialog(
            "Clear Timeline?",
            isPresented: $isConfirmingClear,
            titleVisibility: .visible
        ) {
            Button("Clear Timeline", role: .destructive) {
                model.clearAmbientTurns()
                visual.clearTimelinePhotos()
            }
        } message: {
            Text(visual.moments.isEmpty && library.savedCards.isEmpty
                ? "Every turn and marked moment is removed from this iPhone, meeting transcripts and audio included. This can't be undone."
                : "Every turn, marked moment, photo and shared item is removed from this iPhone, meeting transcripts and audio included. This can't be undone.")
        }
        #if DEBUG
        .confirmationDialog(
            "Replace Timeline with Sample?",
            isPresented: $isConfirmingSample,
            titleVisibility: .visible
        ) {
            Button("Replace Timeline", role: .destructive) {
                model.seedSampleConversation()
            }
        } message: {
            Text("The turns captured so far are overwritten by three scripted days. Debug builds only.")
        }
        #endif
    }
}

// MARK: - Day Header

/// The sleeve with the date: the day's cover, which day it is and what is in it, and at the
/// end, side by side, a step to the day before and to the day after.
private struct AmbientDayHeader: View {
    let dayKey: String
    let todayKey: String
    let day: YapAmbientDay
    let vibesDay: YapVibesDay?
    let isPrivacyLocked: Bool
    let earlier: String?
    let later: String?
    let onSelect: (String) -> Void
    /// The day's page in Vibes, when Vibes has the day.
    let onOpenVibes: (() -> Void)?

    var body: some View {
        HStack(spacing: 0) {
            Button {
                onOpenVibes?()
            } label: {
                HStack(spacing: 12) {
                    YapEditorialCoverSleeve(
                        seed: dayKey,
                        reference: vibesDay?.artwork,
                        palette: vibesDay?.displayPalette,
                        localCoverFilename: vibesDay?.localCoverFilename,
                        style: .ambientSmall,
                        glyph: vibesDay?.glyph ?? "waveform",
                        isLocked: vibesDay?.hidesCover == true
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(title)
                                .font(.yap(20, .bold, relativeTo: .title3, limit: 1.3))
                                .tracking(-0.4)
                                .foregroundStyle(YapEditorialPalette.ink)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                            if onOpenVibes != nil {
                                Image(systemName: "chevron.right")
                                    .font(.yap(11, .semibold, relativeTo: .caption2, limit: 1.2))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        Text(stats)
                            .font(.yap(12, relativeTo: .caption1).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Not disabled without a page to open: that would gray the date out.
            .allowsHitTesting(onOpenVibes != nil)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(title). \(stats)")
            .accessibilityHint(onOpenVibes == nil ? "" : "Shows this day in Vibes")
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("ambient_day_header")

            step("chevron.left", to: earlier, label: "Previous Day")
            step("chevron.right", to: later, label: "Next Day")
        }
        // The last chevron, not its 44 pt, is what lines up with the page's margin.
        .padding(.trailing, -14)
        .padding(.top, 6)
    }

    /// "Today · Dec 20".
    private var title: String {
        let label = YapMeetingLibrary.dayLabel(dayKey)
        guard label == "Today" || label == "Yesterday",
              let date = YapVibesDates.date(fromDayKey: dayKey, calendar: .current) else { return label }
        return "\(label) · \(date.formatted(.dateTime.month(.abbreviated).day()))"
    }

    private var stats: String {
        if isPrivacyLocked, day.hasWords { return "Locked" }
        let line = day.statsLine
        if !line.isEmpty { return line }
        return dayKey == todayKey ? "Nothing saved yet" : "Nothing saved"
    }

    private func step(_ symbol: String, to key: String?, label: String) -> some View {
        Button {
            if let key {
                YapHaptics.light()
                onSelect(key)
            }
        } label: {
            Image(systemName: symbol)
                .font(.yap(15, .semibold, relativeTo: .subheadline, limit: 1.2))
                .foregroundStyle(key == nil ? Color.secondary.opacity(0.3) : Color.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(key == nil)
        .accessibilityLabel(label)
        .accessibilityIdentifier(symbol == "chevron.left" ? "ambient_day_previous" : "ambient_day_next")
    }
}

private extension YapAmbientTimelineRow {
    /// A photo or a clip of Yap's own, which the wall of them has.
    var isTakenInYap: Bool {
        if case .item(.visual) = self { return true }
        return false
    }
}

private extension YapAmbientDay {
    /// There is something on it that Privacy Lock hides. A meeting's row it does not.
    var hasWords: Bool {
        momentCount > 0 || visualCount > 0 || savedCount > 0
    }
}

// MARK: - Filter Tab

/// A filter in plain words, 44 pt tall to a thumb. The chosen one is ink with a 1.5 pt rule
/// under it.
private struct AmbientFilterTab: View {
    let title: String
    var count: Int? = nil
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.yap(14, selected ? .semibold : .medium, relativeTo: .subheadline, limit: 1.25))
                if let count {
                    Text("\(count)")
                        .font(.yap(12, mono: true, relativeTo: .caption1, limit: 1.25))
                        .opacity(0.75)
                }
            }
            .lineLimit(1)
            .foregroundStyle(selected ? YapEditorialPalette.ink : Color.secondary)
            .frame(minHeight: 44)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(selected ? YapEditorialPalette.ink : Color.clear)
                    .frame(height: 1.5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(count.map { "\(title), \($0)" } ?? title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

#if DEBUG
extension YapRemoteMacSession {
    /// A session to look at the card with. Debug builds only.
    static var debugSample: YapRemoteMacSession {
        YapRemoteMacSession(
            macID: UUID(),
            macName: "Mac Studio",
            status: YapRemoteMacStatus(
                macName: "Mac Studio",
                mode: .meeting,
                startedAt: Date().addingTimeInterval(-862).timeIntervalSince1970,
                markCount: 2,
                recentLine: "Let's lock the scope for Friday and ship the keyboard first.",
                updatedAt: Date().timeIntervalSince1970
            )
        )
    }
}
#endif
